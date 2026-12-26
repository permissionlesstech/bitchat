//
// CashuNearbyCodecTests.swift
// bitchatTests
//
// The bytes of a nearby payment against the fixture both platforms read
// (docs/cashu-nearby.md): requests as the wallet app encodes them, every
// message, the emoji code, and input that must be refused.
// This is free and unencumbered software released into the public domain.
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct CashuNearbyCodecTests {
    private struct Fixture: Decodable {
        struct Emoji: Decodable {
            struct Item: Decodable { let e: String; let l: String }
            struct Vector: Decodable {
                let handshakeHash: String, id: String, payerNonce: String, receiverNonce: String, commit: String
                let indexes: [Int], labels: [String]
            }
            let domain: String, commitDomain: String
            let list: [Item]
            let vectors: [Vector]
        }
        /// The members of a request or of a message, whichever the entry is.
        struct Fields: Decodable {
            struct Att: Decodable { let key: String; let formats: [String]; let max: Int? }
            let id: String
            let amount: Int?
            let unit: String?
            let singleUse: Bool?
            let mints: [String]?
            let description: String?
            let noiseKey: String?
            let signingKey: String?
            let creq: String?
            let expires: Int64?
            let direct: Bool?
            let token: String?
            let status: String?
            let reason: UInt8?
            let sas: String?
            let att: Att?
            /// A token with evidence: the payer's key and the encrypted payload.
            let key: String?
            let payload: String?
        }
        struct Request: Decodable { let name: String; let fields: Fields; let creq: String }
        struct Tolerated: Decodable { let name: String; let id: String; let amount: Int; let creq: String }
        struct Text: Decodable { let name: String; let creq: String }
        struct Message: Decodable { let name: String; let type: String; let fields: Fields; let hex: String }
        struct Reject: Decodable { let name: String; let type: String; let hex: String }
        let emoji: Emoji
        let requests: [Request]
        let requestsTolerated: [Tolerated]
        let requestRejects: [Text]
        let requestsWithoutTransport: [Text]
        let messages: [Message]
        let messageRejects: [Reject]
    }

    private final class BundleAnchor: NSObject {}
    private func fixture() throws -> Fixture {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: BundleAnchor.self)
        #endif
        let url = try #require(bundle.url(forResource: "cashu-nearby-v1", withExtension: "json"))
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    private static let kinds: [String: CashuNearbyMessage.Kind] = [
        "request": .request, "cancel": .cancel, "select": .select, "offer": .offer, "token": .token, "receipt": .receipt, "verify": .verify
    ]

    @Test func requestsAreWrittenAndReadAsTheWalletAppDoes() throws {
        let f = try fixture()
        #expect(!f.requests.isEmpty)
        for test in f.requests {
            var request = CashuNearbyRequest(id: test.fields.id, amount: test.fields.amount, singleUse: test.fields.singleUse,
                                             mints: test.fields.mints ?? [], description: test.fields.description,
                                             noiseKey: test.fields.noiseKey, signingKey: test.fields.signingKey,
                                             att: test.fields.att.map { CashuAttOption(k: $0.key, f: $0.formats, mx: $0.max) })
            request.unit = test.fields.unit
            #expect(request.encoded == test.creq, "\(test.name)")
            #expect(CashuNearbyRequest(test.creq) == request, "\(test.name)")
        }
        #expect(f.requests.contains { $0.fields.att?.max != nil } && f.requests.contains { $0.fields.att != nil && $0.fields.att?.max == nil })
        for test in f.requestsTolerated {
            let request = try #require(CashuNearbyRequest(test.creq), "\(test.name)")
            #expect(request.id == test.id && request.amount == test.amount && request.noiseKey != nil, "\(test.name)")
        }
        // What a reader does not know inside `att` is ignored; an expiry is read.
        let extended = try #require(f.requestsTolerated.first { $0.name.contains("members of att") }.flatMap { CashuNearbyRequest($0.creq) }?.att)
        #expect(extended.f == [CashuEvidence.android] && extended.mx == 1023 && extended.exp == 1_900_000_000)
        // Also as a link, and whatever the case of the prefix.
        let first = try #require(f.requests.first)
        #expect(CashuNearbyRequest(" cashu:" + first.creq) == CashuNearbyRequest(first.creq))
        #expect(CashuNearbyRequest("CREQA" + first.creq.dropFirst(5))?.id == first.fields.id)
        for test in f.requestRejects { #expect(CashuNearbyRequest(test.creq) == nil, "\(test.name)") }
        for test in f.requestsWithoutTransport {
            let request = try #require(CashuNearbyRequest(test.creq), "\(test.name)")
            #expect(request.noiseKey == nil, "\(test.name)")
        }
    }

    @Test func messagesAreWrittenAndReadByteForByte() throws {
        let f = try fixture()
        #expect(Set(f.messages.map(\.type)) == Set(Self.kinds.keys))
        let statuses: [String: UInt8] = ["accepted": 1, "rejected": 2, "pending": 0xE1, "unconfirmed": 0xE2, "started": 1, "matched": 2, "stopped": 3]
        for test in f.messages {
            let kind = try #require(Self.kinds[test.type])
            let fields = test.fields
            let message = CashuNearbyMessage(id: fields.id, text: fields.creq ?? fields.token, expires: fields.expires, direct: fields.direct ?? false,
                                             status: fields.status.flatMap { statuses[$0] }, amount: fields.amount, reason: fields.reason,
                                             sas: fields.sas.flatMap { Data(hexString: $0) },
                                             key: fields.key.flatMap { Data(hexString: $0) }, payload: fields.payload)
            let bytes = try #require(Data(hexString: test.hex))
            #expect(CashuNearbyMessage.decode(kind, bytes) == message, "\(test.name)")
            // A reason this version does not know reads as 0 and is not what was on the wire.
            if fields.reason != 0 { #expect(message.encode(kind) == bytes, "\(test.name)") }
        }
        #expect(f.messages.contains { $0.fields.payload != nil } && Set(f.messages.compactMap(\.fields.status)).isSuperset(of: ["pending", "unconfirmed"]))
        #expect(!f.messageRejects.isEmpty)
        for test in f.messageRejects {
            let kind = try #require(Self.kinds[test.type])
            #expect(CashuNearbyMessage.decode(kind, Data(hexString: test.hex) ?? Data()) == nil, "\(test.name) (\(test.type))")
        }
        // What cannot be sent is not encoded.
        #expect(CashuNearbyMessage(id: "").encode(.select) == nil)
        #expect(CashuNearbyMessage(id: String(repeating: "a", count: 256)).encode(.cancel) == nil)
        #expect(CashuNearbyMessage(id: "a", text: String(repeating: "a", count: 0x1_0000)).encode(.token) == nil)
        #expect(CashuNearbyMessage(id: "a", sas: Data(count: 31)).encode(.select) == nil)
        #expect(CashuNearbyMessage(id: "a", status: CashuNearbyMessage.matched, sas: Data(count: 32)).encode(.verify) == nil)
        let key = Data(repeating: 2, count: 33)
        #expect(CashuNearbyMessage(id: "a", key: key, payload: String(repeating: "a", count: 0x1_0000)).encode(.token) == nil)
        #expect(CashuNearbyMessage(id: "a", key: key.dropLast(), payload: "a").encode(.token) == nil)
        #expect(CashuNearbyMessage(id: "a", key: key).encode(.token) == nil)
        #expect(CashuNearbyMessage(id: "a", text: "a", key: key, payload: "a").encode(.token) == nil)
    }

    @Test func theEmojiCodeIsTheWalletApps() throws {
        let f = try fixture()
        #expect(f.emoji.domain == "cashu-nearby-sas-v2" && f.emoji.commitDomain == "cashu-nearby-sas-commit-v2")
        #expect(CashuNearbyEmoji.list.map(\.emoji) == f.emoji.list.map(\.e))
        #expect(CashuNearbyEmoji.list.map(\.label) == f.emoji.list.map(\.l))
        #expect(!f.emoji.vectors.isEmpty)
        for vector in f.emoji.vectors {
            let hash = try #require(Data(hexString: vector.handshakeHash))
            let payerNonce = try #require(Data(hexString: vector.payerNonce))
            #expect(CashuNearbyEmoji.commitment(handshakeHash: hash, id: vector.id, payerNonce: payerNonce).hexEncodedString() == vector.commit)
            let code = CashuNearbyEmoji.code(handshakeHash: hash, id: vector.id, payerNonce: payerNonce,
                                             receiverNonce: try #require(Data(hexString: vector.receiverNonce)))
            #expect(code == vector.indexes.map { CashuNearbyEmoji.list[$0] })
            #expect(code.map(\.label) == vector.labels)
        }
    }
}
