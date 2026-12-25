//
// CashuMintClientTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitSecp256k1
import Foundation
import Testing
@testable import bitchat

@Suite("CashuMintClient Tests")
struct CashuMintClientTests {

    private func makeHTTPResponse(url: URL, statusCode: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: nil)!
    }

    private func makeClient(
        networkAllowed: Bool = true,
        torEnabled: Bool = true,
        torReady: Bool = true,
        handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    ) -> CashuMintClient {
        CashuMintClient(
            dependencies: CashuMintClient.Dependencies(
                isNetworkActivationAllowed: { networkAllowed },
                isTorEnabled: { torEnabled },
                awaitTorReady: { torReady },
                performRequest: handler
            )
        )
    }

    @Test("Mint URL validation enforces HTTPS for clearnet and gates .onion on Tor")
    func validatedMintBaseURLRules() {
        #expect(CashuMintClient.validatedMintBaseURL("https://mint.example.com", allowOnion: false) != nil)
        #expect(CashuMintClient.validatedMintBaseURL("http://mint.example.com", allowOnion: true) == nil)
        #expect(CashuMintClient.validatedMintBaseURL("https://127.0.0.1", allowOnion: true) == nil)
        #expect(CashuMintClient.validatedMintBaseURL("http://example1234567.onion", allowOnion: false) == nil)
        #expect(CashuMintClient.validatedMintBaseURL("http://example1234567.onion", allowOnion: true) != nil)
        #expect(CashuMintClient.validatedMintBaseURL("https://example1234567.onion", allowOnion: true) != nil)
        #expect(CashuMintClient.validatedMintBaseURL("ftp://example1234567.onion", allowOnion: true) == nil)
        #expect(CashuMintClient.validatedMintBaseURL("not a url", allowOnion: true) == nil)
    }

    @Test("Fail-closed network and Tor gates abort before issuing HTTP requests")
    func failClosedNetworkAndTorGates() async {
        let called = CallCounter()
        let disabledClient = makeClient(networkAllowed: false, handler: { req in
            called.increment()
            return (Data(), makeHTTPResponse(url: req.url!, statusCode: 200))
        })
        await #expect(throws: CashuMintError.networkDisabled) {
            _ = try await disabledClient.fetchKeysets(mintURL: "https://mint.example.com")
        }

        let torDownClient = makeClient(networkAllowed: true, torEnabled: true, torReady: false, handler: { req in
            called.increment()
            return (Data(), makeHTTPResponse(url: req.url!, statusCode: 200))
        })
        await #expect(throws: CashuMintError.torUnavailable) {
            _ = try await torDownClient.fetchKeysets(mintURL: "https://mint.example.com")
        }

        let onionNoTorClient = makeClient(networkAllowed: true, torEnabled: false, handler: { req in
            called.increment()
            return (Data(), makeHTTPResponse(url: req.url!, statusCode: 200))
        })
        await #expect(throws: CashuMintError.invalidMintURL) {
            _ = try await onionNoTorClient.fetchKeysets(mintURL: "http://abc123.onion")
        }
        #expect(called.value == 0)
    }

    @Test("NUT-02 fetchKeysets decodes keysets, clamps negative fees, and rejects invalid JSON")
    func fetchKeysetsDecodesAndValidates() async throws {
        let client = makeClient { req in
            #expect(req.httpMethod == "GET")
            #expect(req.url?.path == "/v1/keysets")
            let body = """
            {"keysets":[
                {"id":"00ad268c4d1f5826","unit":"sat","active":true,"input_fee_ppk":100},
                {"id":"00bd268c4d1f5827","unit":"sat","active":false,"input_fee_ppk":-50}
            ]}
            """
            return (Data(body.utf8), self.makeHTTPResponse(url: req.url!, statusCode: 200))
        }

        let keysets = try await client.fetchKeysets(mintURL: "https://mint.example.com/")
        #expect(keysets.count == 2)
        #expect(keysets[0] == CashuKeysetInfo(id: "00ad268c4d1f5826", unit: "sat", active: true, inputFeePPK: 100))
        #expect(keysets[1].inputFeePPK == 0)

        let badClient = makeClient { req in
            (Data("not-json".utf8), self.makeHTTPResponse(url: req.url!, statusCode: 200))
        }
        await #expect(throws: CashuMintError.invalidResponse) {
            _ = try await badClient.fetchKeysets(mintURL: "https://mint.example.com")
        }
    }

    @Test("NUT-01/NUT-02 fetchKeys validates hex keyset ID, verifies NUT-02 commitment, and filters invalid pubkeys")
    func fetchKeysSanitizesAndFilters() async throws {
        // secp256k1 generator point G (valid compressed public key)
        let validPub = "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        let validID = try #require(CashuMintClient.deriveNUT02V1KeysetID(from: [1: validPub]))
        let client = makeClient { req in
            #expect(req.url?.path == "/v1/keys/\(validID)")
            let body = """
            {"keysets":[{"id":"\(validID)","keys":{
                "1":"\(validPub.uppercased())",
                "0":"\(validPub)",
                "-4":"\(validPub)",
                "8":"deadbeef"
            }}]}
            """
            return (Data(body.utf8), self.makeHTTPResponse(url: req.url!, statusCode: 200))
        }

        let keys = try await client.fetchKeys(mintURL: "https://mint.example.com", keysetID: validID.uppercased())
        #expect(keys == [1: validPub])

        // Forged pubkey under the same keyset ID must fail NUT-02 commitment check
        let altPub = "02c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5"
        let forgedCommitmentClient = makeClient { req in
            let body = """
            {"keysets":[{"id":"\(validID)","keys":{"1":"\(altPub)"}}]}
            """
            return (Data(body.utf8), self.makeHTTPResponse(url: req.url!, statusCode: 200))
        }
        await #expect(throws: CashuMintError.invalidResponse) {
            _ = try await forgedCommitmentClient.fetchKeys(mintURL: "https://mint.example.com", keysetID: validID)
        }

        await #expect(throws: CashuMintError.invalidResponse) {
            _ = try await client.fetchKeys(mintURL: "https://mint.example.com", keysetID: "../00ad268c!@#")
        }

        await #expect(throws: CashuMintError.invalidResponse) {
            _ = try await client.fetchKeys(mintURL: "https://mint.example.com", keysetID: "zzz!!!")
        }

        let mismatchedIDClient = makeClient { req in
            let body = """
            {"keysets":[{"id":"00bd999900000000","keys":{"1":"\(validPub)"}}]}
            """
            return (Data(body.utf8), self.makeHTTPResponse(url: req.url!, statusCode: 200))
        }
        await #expect(throws: CashuMintError.invalidResponse) {
            _ = try await mismatchedIDClient.fetchKeys(mintURL: "https://mint.example.com", keysetID: validID)
        }

        let emptyClient = makeClient { req in
            (Data(#"{"keysets":[]}"#.utf8), self.makeHTTPResponse(url: req.url!, statusCode: 200))
        }
        await #expect(throws: CashuMintError.invalidResponse) {
            _ = try await emptyClient.fetchKeys(mintURL: "https://mint.example.com", keysetID: validID)
        }
    }

    @Test("NUT-03 swap strips DLEQ blinding factors and rejects signature count mismatch")
    func swapStripsDLEQAndValidatesSignatureCount() async throws {
        let proof = CashuProof(
            id: "00ad268c4d1f5826",
            amount: 4,
            secret: "secret-1",
            C: "02" + String(repeating: "1", count: 64),
            dleq: CashuDLEQ(e: "aa", s: "bb", r: "secret-blinding-factor")
        )
        let output = CashuBlindedMessage(
            amount: 4,
            id: "00ad268c4d1f5826",
            B_: "02" + String(repeating: "2", count: 64)
        )
        let sig = CashuBlindSignature(
            amount: 4,
            id: "00ad268c4d1f5826",
            C_: "02" + String(repeating: "3", count: 64),
            dleq: nil
        )

        let okClient = makeClient { req in
            #expect(req.httpMethod == "POST")
            #expect(req.url?.path == "/v1/swap")
            let sentJSON = String(data: req.httpBody ?? Data(), encoding: .utf8) ?? ""
            #expect(!sentJSON.contains("secret-blinding-factor"))
            #expect(!sentJSON.contains("dleq"))
            struct Resp: Encodable { let signatures: [CashuBlindSignature] }
            let resp = try JSONEncoder().encode(Resp(signatures: [sig]))
            return (resp, self.makeHTTPResponse(url: req.url!, statusCode: 200))
        }
        let sigs = try await okClient.swap(mintURL: "https://mint.example.com", inputs: [proof], outputs: [output])
        #expect(sigs == [sig])

        // Signature count mismatch must throw .invalidResponse.
        let mismatchClient = makeClient { req in
            (Data(#"{"signatures":[]}"#.utf8), self.makeHTTPResponse(url: req.url!, statusCode: 200))
        }
        await #expect(throws: CashuMintError.invalidResponse) {
            _ = try await mismatchClient.swap(mintURL: "https://mint.example.com", inputs: [proof], outputs: [output])
        }
    }

    @Test("NUT-07 checkStates and NUT-09 restore decode valid payloads and reject malformed responses")
    func checkStatesAndRestore() async throws {
        let yHex = "02" + String(repeating: "c", count: 64)
        let stateClient = makeClient { req in
            #expect(req.url?.path == "/v1/checkstate")
            let body = #"{"states":[{"Y":"\#(yHex.uppercased())","state":"SPENT"}]}"#
            return (Data(body.utf8), self.makeHTTPResponse(url: req.url!, statusCode: 200))
        }
        let states = try await stateClient.checkStates(mintURL: "https://mint.example.com", ys: [yHex])
        #expect(states == [yHex: .spent])

        let out = CashuBlindedMessage(amount: 2, id: "00ad268c4d1f5826", B_: "02" + String(repeating: "4", count: 64))
        let sig = CashuBlindSignature(amount: 2, id: "00ad268c4d1f5826", C_: "02" + String(repeating: "5", count: 64), dleq: nil)
        let restoreClient = makeClient { req in
            #expect(req.url?.path == "/v1/restore")
            struct Resp: Encodable { let outputs: [CashuBlindedMessage]; let signatures: [CashuBlindSignature] }
            let data = try JSONEncoder().encode(Resp(outputs: [out], signatures: [sig]))
            return (data, self.makeHTTPResponse(url: req.url!, statusCode: 200))
        }
        let restored = try await restoreClient.restore(mintURL: "https://mint.example.com", outputs: [out])
        #expect(restored.count == 1)
        #expect(restored[0].0 == out)
        #expect(restored[0].1 == sig)

        // Mismatched restore array lengths must throw .invalidResponse.
        let badRestore = makeClient { req in
            struct Resp: Encodable { let outputs: [CashuBlindedMessage]; let signatures: [CashuBlindSignature] }
            let data = try JSONEncoder().encode(Resp(outputs: [out], signatures: []))
            return (data, self.makeHTTPResponse(url: req.url!, statusCode: 200))
        }
        await #expect(throws: CashuMintError.invalidResponse) {
            _ = try await badRestore.restore(mintURL: "https://mint.example.com", outputs: [out])
        }
    }

    @Test("NUT-07 checkStates collapses conflicting duplicate Y rows fail-closed to pending")
    func checkStatesNormalizesDuplicatesFailClosed() async throws {
        let yPendingSpent = "02" + String(repeating: "a", count: 64)
        let ySpentPending = "02" + String(repeating: "b", count: 64)
        let yUnspentSpent = "02" + String(repeating: "c", count: 64)
        let yIdenticalSpent = "02" + String(repeating: "d", count: 64)

        let client = makeClient { req in
            #expect(req.url?.path == "/v1/checkstate")
            let body = """
            {"states":[
                {"Y":"\(yPendingSpent.uppercased())","state":"PENDING"},
                {"Y":"\(yPendingSpent)","state":"SPENT"},
                {"Y":"\(ySpentPending)","state":"SPENT"},
                {"Y":"\(ySpentPending.uppercased())","state":"PENDING"},
                {"Y":"\(yUnspentSpent.uppercased())","state":"UNSPENT"},
                {"Y":"\(yUnspentSpent)","state":"SPENT"},
                {"Y":"  \(yIdenticalSpent.uppercased()) ","state":"SPENT"},
                {"Y":"\(yIdenticalSpent)","state":"SPENT"},
                {"Y":"   ","state":"SPENT"}
            ]}
            """
            return (Data(body.utf8), self.makeHTTPResponse(url: req.url!, statusCode: 200))
        }

        let states = try await client.checkStates(
            mintURL: "https://mint.example.com",
            ys: [yPendingSpent, ySpentPending, yUnspentSpent, yIdenticalSpent]
        )
        #expect(states.count == 4)
        #expect(states[yPendingSpent] == .pending)
        #expect(states[ySpentPending] == .pending)
        #expect(states[yUnspentSpent] == .pending)
        #expect(states[yIdenticalSpent] == .spent)

        let normalizedDict = CashuMintClient.normalizeCheckStates([
            yPendingSpent: .spent,
            yPendingSpent.uppercased(): .pending,
            yUnspentSpent: .unspent,
            yUnspentSpent.uppercased(): .spent,
            yIdenticalSpent.uppercased(): .spent,
            "": .spent
        ])
        #expect(normalizedDict == [
            yPendingSpent: .pending,
            yUnspentSpent: .pending,
            yIdenticalSpent: .spent
        ])
    }

    @Test("NUT-07 checkStates ignores rows whose Y is not a requested proof")
    func checkStatesIgnoresRowsForProofsNotRequested() async throws {
        let yPaddedOnly = "02" + String(repeating: "a", count: 64)
        let yPaddedConflict = "02" + String(repeating: "b", count: 64)
        let yUppercase = "02" + String(repeating: "c", count: 64)
        let yNotRequested = "02" + String(repeating: "d", count: 64)

        let client = makeClient { req in
            #expect(req.url?.path == "/v1/checkstate")
            let body = """
            {"states":[
                {"Y":" \(yPaddedOnly) ","state":"SPENT"},
                {"Y":"\(yPaddedConflict)","state":"UNSPENT"},
                {"Y":"\(yPaddedConflict)\\n","state":"SPENT"},
                {"Y":"\(yUppercase.uppercased())","state":"SPENT"},
                {"Y":"\(yNotRequested)","state":"SPENT"},
                {"Y":"","state":"SPENT"}
            ]}
            """
            return (Data(body.utf8), self.makeHTTPResponse(url: req.url!, statusCode: 200))
        }

        let states = try await client.checkStates(
            mintURL: "https://mint.example.com",
            ys: [yPaddedOnly, yPaddedConflict, yUppercase]
        )
        // A padded row is not an answer for the proof: it sets no state and creates no
        // conflict. Hex case still matches, and a row for another proof is dropped.
        #expect(states == [
            yPaddedConflict: .unspent,
            yUppercase: .spent
        ])
    }

    @Test("HTTP error classification distinguishes 4xx mint rejections from ambiguous 5xx server failures")
    func httpErrorClassificationPreserves5xxForRecovery() async {
        let client400Detail = makeClient { req in
            (Data(#"{"detail":"Token already spent"}"#.utf8), self.makeHTTPResponse(url: req.url!, statusCode: 400))
        }
        await #expect(throws: CashuMintError.mintRejected("Token already spent")) {
            _ = try await client400Detail.fetchKeysets(mintURL: "https://mint.example.com")
        }

        let client404Plain = makeClient { req in
            (Data("not found".utf8), self.makeHTTPResponse(url: req.url!, statusCode: 404))
        }
        await #expect(throws: CashuMintError.httpError(404)) {
            _ = try await client404Plain.fetchKeysets(mintURL: "https://mint.example.com")
        }

        // Critical invariant: 5xx with a `detail` JSON field MUST NOT become `.mintRejected`
        // so pending NUT-09 recovery intents are preserved.
        let client500Detail = makeClient { req in
            (Data(#"{"detail":"internal error"}"#.utf8), self.makeHTTPResponse(url: req.url!, statusCode: 500))
        }
        await #expect(throws: CashuMintError.httpError(500)) {
            _ = try await client500Detail.fetchKeysets(mintURL: "https://mint.example.com")
        }
    }

    @Test("Revalidates network activation after Tor readiness so a temporary Tor lease cannot release a pre-wipe request")
    func revalidatesActivationAfterTorReadiness() async {
        let called = CallCounter()
        let allowed = AtomicBoolBox(true)
        let client = CashuMintClient(
            dependencies: CashuMintClient.Dependencies(
                isNetworkActivationAllowed: { allowed.value },
                isTorEnabled: { true },
                awaitTorReady: {
                    // Simulate panic wipe closing normal activation while a temporary
                    // Tor lease brings Tor to ready.
                    allowed.set(false)
                    return true
                },
                performRequest: { req in
                    called.increment()
                    return (Data(), self.makeHTTPResponse(url: req.url!, statusCode: 200))
                }
            )
        )

        let yHex = "02" + String(repeating: "a", count: 64)
        await #expect(throws: CashuMintError.networkDisabled) {
            _ = try await client.checkStates(mintURL: "https://mint.example.com", ys: [yHex])
        }
        #expect(called.value == 0)
    }

    @Test("resetForPanic aborts an in-flight mint request even if network activation remains allowed")
    func resetForPanicAbortsInFlightMintRequest() async {
        let called = CallCounter()
        let clientBox = ClientBox()
        let client = CashuMintClient(
            dependencies: CashuMintClient.Dependencies(
                isNetworkActivationAllowed: { true },
                isTorEnabled: { true },
                awaitTorReady: {
                    clientBox.client?.resetForPanic()
                    return true
                },
                performRequest: { req in
                    called.increment()
                    return (Data(), self.makeHTTPResponse(url: req.url!, statusCode: 200))
                }
            )
        )
        clientBox.client = client

        let yHex = "02" + String(repeating: "b", count: 64)
        await #expect(throws: CashuMintError.networkDisabled) {
            _ = try await client.checkStates(mintURL: "https://mint.example.com", ys: [yHex])
        }
        #expect(called.value == 0)
    }

    @Test("fetchVerifiedKeyset validates NUT-02 v2 commitment and returns unit and input_fee_ppk")
    func fetchVerifiedKeysetValidatesNUT02V2CommitmentAndReturnsMetadata() async throws {
        let priv = try BitSecp256k1.SchnorrPrivateKey()
        let pubHex = try BitSecp256k1.publicKeyFromPrivateKey(priv.dataRepresentation).hexEncodedString().lowercased()
        let keys = [1: pubHex]
        let validV2ID = try #require(
            CashuMintClient.deriveNUT02V2KeysetID(from: keys, unit: "sat", inputFeePPK: 100, finalExpiry: nil)
        )
        let forgedV2ID = String(validV2ID.prefix(16)) + String(repeating: "a", count: 50)

        let validClient = CashuMintClient(
            dependencies: CashuMintClient.Dependencies(
                isNetworkActivationAllowed: { true },
                isTorEnabled: { false },
                awaitTorReady: { true },
                performRequest: { req in
                    let body = try JSONSerialization.data(withJSONObject: [
                        "keysets": [[
                            "id": validV2ID,
                            "unit": "sat",
                            "input_fee_ppk": 100,
                            "keys": ["1": pubHex]
                        ]]
                    ])
                    return (body, self.makeHTTPResponse(url: req.url!, statusCode: 200))
                }
            )
        )
        let meta = try await validClient.fetchVerifiedKeyset(mintURL: "https://mint.example.com", keysetID: validV2ID)
        #expect(meta.id == validV2ID)
        #expect(meta.unit == "sat")
        #expect(meta.inputFeePPK == 100)
        #expect(meta.keys == keys)

        // Forged 50-hex suffix must fail NUT-02 v2 commitment check with .invalidResponse.
        let forgedClient = CashuMintClient(
            dependencies: CashuMintClient.Dependencies(
                isNetworkActivationAllowed: { true },
                isTorEnabled: { false },
                awaitTorReady: { true },
                performRequest: { req in
                    let body = try JSONSerialization.data(withJSONObject: [
                        "keysets": [[
                            "id": forgedV2ID,
                            "unit": "sat",
                            "input_fee_ppk": 100,
                            "keys": ["1": pubHex]
                        ]]
                    ])
                    return (body, self.makeHTTPResponse(url: req.url!, statusCode: 200))
                }
            )
        )
        await #expect(throws: CashuMintError.invalidResponse) {
            _ = try await forgedClient.fetchVerifiedKeyset(mintURL: "https://mint.example.com", keysetID: forgedV2ID)
        }
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0
    var value: Int { lock.withLock { storage } }
    func increment() { lock.withLock { storage += 1 } }
}

private final class AtomicBoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Bool
    init(_ initial: Bool) { storage = initial }
    var value: Bool { lock.withLock { storage } }
    func set(_ newValue: Bool) { lock.withLock { storage = newValue } }
}

private final class ClientBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: CashuMintClient?
    var client: CashuMintClient? {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}
