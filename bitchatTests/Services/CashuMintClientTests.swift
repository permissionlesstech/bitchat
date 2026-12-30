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

    @Test("NUT-02 keyset IDs match the spec vectors, which commit to every key including 2^63")
    func keysetIDsMatchNUT02SpecVectors() {
        #expect(CashuMintClient.deriveNUT02V1KeysetID(from: NUT02SpecVectors.fourKeys) == "00456a94ab4e1c46")
        #expect(CashuMintClient.deriveNUT02V1KeysetID(from: NUT02SpecVectors.sixtyFourKeys) == "000f01df73ea149a")
        #expect(
            CashuMintClient.deriveNUT02V2KeysetID(
                from: NUT02SpecVectors.fourKeys, unit: "sat", inputFeePPK: 100, finalExpiry: 2_059_210_353
            ) == "015ba18a8adcd02e715a58358eb618da4a4b3791151a4bee5e968bb88406ccf76a"
        )
        #expect(
            CashuMintClient.deriveNUT02V2KeysetID(
                from: NUT02SpecVectors.sixtyFourKeys, unit: "sat", inputFeePPK: 0, finalExpiry: 2_059_210_353
            ) == "01ab6aa4ff30390da34986d84be5274b48ad7a74265d791095bfc39f4098d9764f"
        )
        #expect(
            CashuMintClient.deriveNUT02V2KeysetID(
                from: NUT02SpecVectors.sixtyFourKeys, unit: "sat", inputFeePPK: 0, finalExpiry: nil
            ) == "012fbb01a4e200c76df911eeba3b8fe1831202914b24664f4bccbd25852a6708f8"
        )
    }

    @Test("NUT-02 fetchKeys accepts a standard 64-key keyset and returns the amounts that fit Int")
    func fetchKeysAcceptsSixtyFourKeyKeysets() async throws {
        let allKeys = NUT02SpecVectors.sixtyFourKeys
        #expect(allKeys.count == 64)
        #expect(allKeys[1 << 63] != nil)
        // The 2^63 key takes part in the ID but can never be a proof amount in this wallet.
        var usableKeys: [Int: String] = [:]
        for (amount, pubHex) in allKeys {
            if let usableAmount = Int(exactly: amount) {
                usableKeys[usableAmount] = pubHex
            }
        }
        #expect(usableKeys.count == 63)

        let keysets: [(id: String, extraFields: String)] = [
            ("000f01df73ea149a", ""),
            (
                "01ab6aa4ff30390da34986d84be5274b48ad7a74265d791095bfc39f4098d9764f",
                #","unit":"sat","input_fee_ppk":0,"final_expiry":2059210353"#
            ),
            (
                "012fbb01a4e200c76df911eeba3b8fe1831202914b24664f4bccbd25852a6708f8",
                #","unit":"sat","input_fee_ppk":0"#
            )
        ]
        for keyset in keysets {
            let client = makeClient { req in
                let body = #"{"keysets":[{"id":"\#(keyset.id)"\#(keyset.extraFields),"keys":\#(NUT02SpecVectors.keysJSON(allKeys))}]}"#
                return (Data(body.utf8), self.makeHTTPResponse(url: req.url!, statusCode: 200))
            }
            let keys = try await client.fetchKeys(mintURL: "https://mint.example.com", keysetID: keyset.id)
            #expect(keys == usableKeys)

            // The ID commits to all 64 keys, so an answer without the 2^63 key is refused.
            let truncatedClient = makeClient { req in
                let withoutTopKey = allKeys.filter { $0.key != 1 << 63 }
                let body = #"{"keysets":[{"id":"\#(keyset.id)"\#(keyset.extraFields),"keys":\#(NUT02SpecVectors.keysJSON(withoutTopKey))}]}"#
                return (Data(body.utf8), self.makeHTTPResponse(url: req.url!, statusCode: 200))
            }
            await #expect(throws: CashuMintError.invalidResponse) {
                _ = try await truncatedClient.fetchKeys(mintURL: "https://mint.example.com", keysetID: keyset.id)
            }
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

/// Keysets from the NUT-02 test vectors (cashubtc/nuts, `tests/02-tests.md`, versions 1 and 2).
/// The 64-key set is the standard power-of-two ladder from 1 to 2^63.
private enum NUT02SpecVectors {
    static let fourKeys: [UInt64: String] = [
        1: "03a40f20667ed53513075dc51e715ff2046cad64eb68960632269ba7f0210e38bc",
        2: "03fd4ce5a16b65576145949e6f99f445f8249fee17c606b688b504a849cdc452de",
        4: "02648eccfa4c026960966276fa5a4cae46ce0fd432211a4f449bf84f13aa5f8303",
        8: "02fdfd6796bfeac490cbee12f778f867f0a2c68f6508d17c649759ea0dc3547528"
    ]

    static let sixtyFourKeys: [UInt64: String] = [
        1: "03ba786a2c0745f8c30e490288acd7a72dd53d65afd292ddefa326a4a3fa14c566",
        2: "03361cd8bd1329fea797a6add1cf1990ffcf2270ceb9fc81eeee0e8e9c1bd0cdf5",
        4: "036e378bcf78738ddf68859293c69778035740e41138ab183c94f8fee7572214c7",
        8: "03909d73beaf28edfb283dbeb8da321afd40651e8902fcf5454ecc7d69788626c0",
        16: "028a36f0e6638ea7466665fe174d958212723019ec08f9ce6898d897f88e68aa5d",
        32: "03a97a40e146adee2687ac60c2ba2586a90f970de92a9d0e6cae5a4b9965f54612",
        64: "03ce86f0c197aab181ddba0cfc5c5576e11dfd5164d9f3d4a3fc3ffbbf2e069664",
        128: "0284f2c06d938a6f78794814c687560a0aabab19fe5e6f30ede38e113b132a3cb9",
        256: "03b99f475b68e5b4c0ba809cdecaae64eade2d9787aa123206f91cd61f76c01459",
        512: "03d4db82ea19a44d35274de51f78af0a710925fe7d9e03620b84e3e9976e3ac2eb",
        1024: "031fbd4ba801870871d46cf62228a1b748905ebc07d3b210daf48de229e683f2dc",
        2048: "0276cedb9a3b160db6a158ad4e468d2437f021293204b3cd4bf6247970d8aff54b",
        4096: "02fc6b89b403ee9eb8a7ed457cd3973638080d6e04ca8af7307c965c166b555ea2",
        8192: "0320265583e916d3a305f0d2687fcf2cd4e3cd03a16ea8261fda309c3ec5721e21",
        16384: "036e41de58fdff3cb1d8d713f48c63bc61fa3b3e1631495a444d178363c0d2ed50",
        32768: "0365438f613f19696264300b069d1dad93f0c60a37536b72a8ab7c7366a5ee6c04",
        65536: "02408426cfb6fc86341bac79624ba8708a4376b2d92debdf4134813f866eb57a8d",
        131072: "031063e9f11c94dc778c473e968966eac0e70b7145213fbaff5f7a007e71c65f41",
        262144: "02f2a3e808f9cd168ec71b7f328258d0c1dda250659c1aced14c7f5cf05aab4328",
        524288: "038ac10de9f1ff9395903bb73077e94dbf91e9ef98fd77d9a2debc5f74c575bc86",
        1048576: "0203eaee4db749b0fc7c49870d082024b2c31d889f9bc3b32473d4f1dfa3625788",
        2097152: "033cdb9d36e1e82ae652b7b6a08e0204569ec7ff9ebf85d80a02786dc7fe00b04c",
        4194304: "02c8b73f4e3a470ae05e5f2fe39984d41e9f6ae7be9f3b09c9ac31292e403ac512",
        8388608: "025bbe0cfce8a1f4fbd7f3a0d4a09cb6badd73ef61829dc827aa8a98c270bc25b0",
        16777216: "037eec3d1651a30a90182d9287a5c51386fe35d4a96839cf7969c6e2a03db1fc21",
        33554432: "03280576b81a04e6abd7197f305506476f5751356b7643988495ca5c3e14e5c262",
        67108864: "03268bfb05be1dbb33ab6e7e00e438373ca2c9b9abc018fdb452d0e1a0935e10d3",
        134217728: "02573b68784ceba9617bbcc7c9487836d296aa7c628c3199173a841e7a19798020",
        268435456: "0234076b6e70f7fbf755d2227ecc8d8169d662518ee3a1401f729e2a12ccb2b276",
        536870912: "03015bd88961e2a466a2163bd4248d1d2b42c7c58a157e594785e7eb34d880efc9",
        1073741824: "02c9b076d08f9020ebee49ac8ba2610b404d4e553a4f800150ceb539e9421aaeee",
        2147483648: "034d592f4c366afddc919a509600af81b489a03caf4f7517c2b3f4f2b558f9a41a",
        4294967296: "037c09ecb66da082981e4cbdb1ac65c0eb631fc75d85bed13efb2c6364148879b5",
        8589934592: "02b4ebb0dda3b9ad83b39e2e31024b777cc0ac205a96b9a6cfab3edea2912ed1b3",
        17179869184: "026cc4dacdced45e63f6e4f62edbc5779ccd802e7fabb82d5123db879b636176e9",
        34359738368: "02b2cee01b7d8e90180254459b8f09bbea9aad34c3a2fd98c85517ecfc9805af75",
        68719476736: "037a0c0d564540fc574b8bfa0253cca987b75466e44b295ed59f6f8bd41aace754",
        137438953472: "021df6585cae9b9ca431318a713fd73dbb76b3ef5667957e8633bca8aaa7214fb6",
        274877906944: "02b8f53dde126f8c85fa5bb6061c0be5aca90984ce9b902966941caf963648d53a",
        549755813888: "029cc8af2840d59f1d8761779b2496623c82c64be8e15f9ab577c657c6dd453785",
        1099511627776: "03e446fdb84fad492ff3a25fc1046fb9a93a5b262ebcd0151caa442ea28959a38a",
        2199023255552: "02d6b25bd4ab599dd0818c55f75702fde603c93f259222001246569018842d3258",
        4398046511104: "03397b522bb4e156ec3952d3f048e5a986c20a00718e5e52cd5718466bf494156a",
        8796093022208: "02d1fb9e78262b5d7d74028073075b80bb5ab281edcfc3191061962c1346340f1e",
        17592186044416: "030d3f2ad7a4ca115712ff7f140434f802b19a4c9b2dd1c76f3e8e80c05c6a9310",
        35184372088832: "03e325b691f292e1dfb151c3fb7cad440b225795583c32e24e10635a80e4221c06",
        70368744177664: "03bee8f64d88de3dee21d61f89efa32933da51152ddbd67466bef815e9f93f8fd1",
        140737488355328: "0327244c9019a4892e1f04ba3bf95fe43b327479e2d57c25979446cc508cd379ed",
        281474976710656: "02fb58522cd662f2f8b042f8161caae6e45de98283f74d4e99f19b0ea85e08a56d",
        562949953421312: "02adde4b466a9d7e59386b6a701a39717c53f30c4810613c1b55e6b6da43b7bc9a",
        1125899906842624: "038eeda11f78ce05c774f30e393cda075192b890d68590813ff46362548528dca9",
        2251799813685248: "02ec13e0058b196db80f7079d329333b330dc30c000dbdd7397cbbc5a37a664c4f",
        4503599627370496: "02d2d162db63675bd04f7d56df04508840f41e2ad87312a3c93041b494efe80a73",
        9007199254740992: "0356969d6aef2bb40121dbd07c68b6102339f4ea8e674a9008bb69506795998f49",
        18014398509481984: "02f4e667567ebb9f4e6e180a4113bb071c48855f657766bb5e9c776a880335d1d6",
        36028797018963968: "0385b4fe35e41703d7a657d957c67bb536629de57b7e6ee6fe2130728ef0fc90b0",
        72057594037927936: "02b2bc1968a6fddbcc78fb9903940524824b5f5bed329c6ad48a19b56068c144fd",
        144115188075855872: "02e0dbb24f1d288a693e8a49bc14264d1276be16972131520cf9e055ae92fba19a",
        288230376151711744: "03efe75c106f931a525dc2d653ebedddc413a2c7d8cb9da410893ae7d2fa7d19cc",
        576460752303423488: "02c7ec2bd9508a7fc03f73c7565dc600b30fd86f3d305f8f139c45c404a52d958a",
        1152921504606846976: "035a6679c6b25e68ff4e29d1c7ef87f21e0a8fc574f6a08c1aa45ff352c1d59f06",
        2305843009213693952: "033cdc225962c052d485f7cfbf55a5b2367d200fe1fe4373a347deb4cc99e9a099",
        4611686018427387904: "024a4b806cf413d14b294719090a9da36ba75209c7657135ad09bc65328fba9e6f",
        9223372036854775808: "0377a6fe114e291a8d8e991627c38001c8305b23b9e98b1c7b1893f5cd0dda6cad"
    ]

    static func keysJSON(_ keys: [UInt64: String]) -> String {
        let pairs = keys.map { #""\#($0.key)":"\#($0.value)""# }
        return "{" + pairs.joined(separator: ",") + "}"
    }
}
