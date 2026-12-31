//
// CashuTokenDecoderTests.swift
// bitchatTests
//
// Tests for the Cashu token summary decoder: V3 JSON decode, minimal V4
// CBOR traversal, URI normalization, detection ranges, and adversarial
// (truncated / garbage / huge) input. The decoder renders attacker-controlled
// message content, so "never crash" matters as much as "decode correctly".
// This is free and unencumbered software released into the public domain.
//

import Foundation
import Testing
@testable import bitchat

struct CashuTokenDecoderTests {

    // MARK: - Token Builders

    private func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func makeV3Token(
        entries: [(mint: String, amounts: [Int])],
        unit: String? = "sat",
        memo: String? = nil
    ) -> String {
        var json: [String: Any] = [
            "token": entries.enumerated().map { entryIndex, entry in
                [
                    "mint": entry.mint,
                    "proofs": entry.amounts.enumerated().map { proofIndex, amount in
                        [
                            "amount": amount,
                            "id": "009a1f293253e41e",
                            "secret": "s-\(entryIndex)-\(proofIndex)",
                            "C": "02c"
                        ] as [String: Any]
                    }
                ] as [String: Any]
            }
        ]
        if let unit { json["unit"] = unit }
        if let memo { json["memo"] = memo }
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: json)
        } catch {
            fatalError("Failed to encode test V3 Cashu token: \(error)")
        }
        return "cashuA" + base64URL(data)
    }

    /// Tiny deterministic CBOR encoder (definite lengths only) for building
    /// V4 test tokens without depending on the decoder under test.
    private enum CBOREncode {
        static func head(_ major: UInt8, _ value: UInt64) -> [UInt8] {
            switch value {
            case 0...23:
                return [(major << 5) | UInt8(value)]
            case 24...0xFF:
                return [(major << 5) | 24, UInt8(value)]
            case 0x100...0xFFFF:
                return [(major << 5) | 25, UInt8(value >> 8), UInt8(value & 0xFF)]
            default:
                return [(major << 5) | 26,
                        UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
                        UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
            }
        }
        static func uint(_ v: UInt64) -> [UInt8] { head(0, v) }
        static func bytes(_ b: [UInt8]) -> [UInt8] { head(2, UInt64(b.count)) + b }
        static func text(_ s: String) -> [UInt8] {
            let utf8 = Array(s.utf8)
            return head(3, UInt64(utf8.count)) + utf8
        }
        static func array(_ items: [[UInt8]]) -> [UInt8] {
            head(4, UInt64(items.count)) + items.flatMap { $0 }
        }
        static func map(_ pairs: [(String, [UInt8])]) -> [UInt8] {
            head(5, UInt64(pairs.count)) + pairs.flatMap { text($0.0) + $0.1 }
        }
        static func tag(_ number: UInt64, _ body: [UInt8]) -> [UInt8] {
            head(6, number) + body
        }
    }

    private func makeV4Token(
        mint: String = "https://mint.example.com",
        unit: String = "sat",
        memo: String? = nil,
        amounts: [UInt64] = [1, 4]
    ) -> String {
        "cashuB" + base64URL(makeV4Payload(mint: mint, unit: unit, memo: memo, amounts: amounts))
    }

    private func makeV4Payload(
        mint: String = "https://mint.example.com",
        unit: String = "sat",
        memo: String? = nil,
        amounts: [UInt64] = [1, 4],
        extensions: [(String, [UInt8])] = []
    ) -> Data {
        var pairs: [(String, [UInt8])] = [
            ("m", CBOREncode.text(mint)),
            ("u", CBOREncode.text(unit))
        ]
        if let memo { pairs.append(("d", CBOREncode.text(memo))) }
        let proofs = amounts.enumerated().map { index, amount in
            CBOREncode.map([
                ("a", CBOREncode.uint(amount)),
                ("s", CBOREncode.text("secret-\(index)")),
                ("c", CBOREncode.bytes([0x02] + Array(repeating: 0xAB, count: 32)))
            ])
        }
        pairs.append(("t", CBOREncode.array([
            CBOREncode.map([
                ("i", CBOREncode.bytes([0x00, 0xAD, 0x26, 0x8C])),
                ("p", CBOREncode.array(proofs))
            ])
        ])))
        return Data(CBOREncode.map(pairs + extensions))
    }

    // MARK: - V3 Decode

    @Test func v3DecodeValidToken() {
        let token = makeV3Token(
            entries: [("https://mint.example.com", [2, 8])],
            unit: "sat",
            memo: "thanks!"
        )
        let info = CashuTokenDecoder.decode(token)
        #expect(info != nil)
        #expect(info?.version == "A")
        #expect(info?.amount == 10)
        #expect(info?.unit == "sat")
        #expect(info?.mintHost == "mint.example.com")
        #expect(info?.memo == "thanks!")
        #expect(info?.displayAmount == "10 sat")
    }

    @Test func v3AmountSumsAcrossEntriesAndProofs() {
        let token = makeV3Token(entries: [
            ("https://a.mint.example", [1, 2, 4]),
            ("https://b.mint.example", [8, 16])
        ])
        let info = CashuTokenDecoder.decode(token)
        #expect(info?.amount == 31)
        // Multi-mint V3 tokens show the first host plus additional mint count, matching CashuWalletStore.
        #expect(info?.mintHost == "a.mint.example +1")
    }

    @Test func multiMintV3SummaryLabelsAdditionalMintsAndHidesUnresolvedHost() throws {
        // Same host repeated across entries stays a single host label.
        let sameHost = makeV3Token(entries: [
            ("https://a.mint.example", [1]),
            ("https://A.MINT.EXAMPLE/", [2])
        ])
        #expect(CashuTokenDecoder.decode(sameHost)?.mintHost == "a.mint.example")

        // Three distinct hosts show "+2".
        let threeHosts = makeV3Token(entries: [
            ("https://a.mint.example", [1]),
            ("https://b.mint.example", [2]),
            ("https://c.mint.example", [4])
        ])
        #expect(CashuTokenDecoder.decode(threeHosts)?.mintHost == "a.mint.example +2")

        // Mixed valid first mint + missing/invalid second mint must not attribute the total to the first mint.
        let mixedMintJSON: [String: Any] = [
            "token": [
                ["mint": "https://trusted.mint.example", "proofs": [["amount": 1, "secret": "s1"]]],
                ["proofs": [["amount": 99_999, "secret": "s2"]]]
            ]
        ]
        let mixedToken = "cashuA" + base64URL(try JSONSerialization.data(withJSONObject: mixedMintJSON))
        #expect(CashuTokenDecoder.decode(mixedToken)?.mintHost == nil)
    }

    @Test func multiMintV3DeduplicatesHostsBeforeTruncation() {
        let sharedPrefix = String(repeating: "a", count: 40) + ".sub1234"
        #expect(sharedPrefix.count == 48)
        let firstHost = sharedPrefix + ".one.example"
        let secondHost = sharedPrefix + ".two.example"

        // Distinct DNS hosts sharing the first 48 characters must still show "+1".
        let distinctLongHosts = makeV3Token(entries: [
            ("https://\(firstHost)", [1]),
            ("https://\(secondHost)", [2])
        ])
        #expect(CashuTokenDecoder.decode(distinctLongHosts)?.mintHost == "\(sharedPrefix) +1")

        // The same >48-char host repeated across entries stays a single truncated label.
        let sameLongHost = makeV3Token(entries: [
            ("https://\(firstHost)", [1]),
            ("https://\(firstHost.uppercased())/", [2])
        ])
        #expect(CashuTokenDecoder.decode(sameLongHost)?.mintHost == sharedPrefix)
    }

    @Test func duplicateProofSecretsDoNotInflateSummaryOrPassStrict() throws {
        // V3: repeated secret within the same mint (even across canonicalized mint URL variants)
        let v3SameEntryJSON: [String: Any] = [
            "token": [[
                "mint": "https://mint.example.com",
                "proofs": [
                    ["amount": 8, "id": "009a1f293253e41e", "secret": "dup-8", "C": "02c"],
                    ["amount": 8, "id": "009a1f293253e41e", "secret": "dup-8", "C": "02c"]
                ]
            ]]
        ]
        let v3SameEntry = "cashuA" + base64URL(try JSONSerialization.data(withJSONObject: v3SameEntryJSON))
        #expect(CashuTokenDecoder.decode(v3SameEntry)?.amount == nil)
        #expect(CashuTokenDecoder.decode(v3SameEntry, strict: true) == nil)

        let v3CanonicalDupJSON: [String: Any] = [
            "token": [
                ["mint": "https://mint.example.com/", "proofs": [["amount": 8, "secret": "dup-8"]]],
                ["mint": "https://MINT.EXAMPLE.COM", "proofs": [["amount": 8, "secret": "dup-8"]]]
            ]
        ]
        let v3CanonicalDup = "cashuA" + base64URL(try JSONSerialization.data(withJSONObject: v3CanonicalDupJSON))
        #expect(CashuTokenDecoder.decode(v3CanonicalDup)?.amount == nil)
        #expect(CashuTokenDecoder.decode(v3CanonicalDup, strict: true) == nil)

        // V3: same secret on two distinct mints is valid (mints track spent sets independently).
        let v3DifferentMintsJSON: [String: Any] = [
            "token": [
                ["mint": "https://a.mint.example", "proofs": [["amount": 4, "secret": "shared"]]],
                ["mint": "https://b.mint.example", "proofs": [["amount": 8, "secret": "shared"]]]
            ]
        ]
        let v3DifferentMints = "cashuA" + base64URL(try JSONSerialization.data(withJSONObject: v3DifferentMintsJSON))
        #expect(CashuTokenDecoder.decode(v3DifferentMints)?.amount == 12)
        #expect(CashuTokenDecoder.decode(v3DifferentMints, strict: true)?.amount == 12)

        // V4: repeated secret within one group and across groups of the same token.
        let validC = CBOREncode.bytes([0x02] + Array(repeating: 0xAB, count: 32))
        let dupProof = CBOREncode.map([
            ("a", CBOREncode.uint(8)),
            ("s", CBOREncode.text("dup-8")),
            ("c", validC)
        ])
        let v4SameGroup = "cashuB" + base64URL(Data(CBOREncode.map([
            ("m", CBOREncode.text("https://mint.example.com")),
            ("u", CBOREncode.text("sat")),
            ("t", CBOREncode.array([
                CBOREncode.map([
                    ("i", CBOREncode.bytes([0x00, 0xAD, 0x26, 0x8C])),
                    ("p", CBOREncode.array([dupProof, dupProof]))
                ])
            ]))
        ])))
        #expect(CashuTokenDecoder.decode(v4SameGroup)?.amount == nil)
        #expect(CashuTokenDecoder.decode(v4SameGroup, strict: true) == nil)

        let v4CrossGroup = "cashuB" + base64URL(Data(CBOREncode.map([
            ("m", CBOREncode.text("https://mint.example.com")),
            ("u", CBOREncode.text("sat")),
            ("t", CBOREncode.array([
                CBOREncode.map([
                    ("i", CBOREncode.bytes([0x00, 0xAD, 0x26, 0x8C])),
                    ("p", CBOREncode.array([dupProof]))
                ]),
                CBOREncode.map([
                    ("i", CBOREncode.bytes([0x00, 0xAD, 0x26, 0x8D])),
                    ("p", CBOREncode.array([dupProof]))
                ])
            ]))
        ])))
        #expect(CashuTokenDecoder.decode(v4CrossGroup)?.amount == nil)
        #expect(CashuTokenDecoder.decode(v4CrossGroup, strict: true) == nil)
    }

    @Test func duplicateSecretCheckUsesUTF8BytesInV3AndV4() throws {
        // Canonically equivalent in Swift String, but distinct UTF-8 byte sequences (and secretPointY).
        let angstrom = "\u{212B}"
        let aRing = "\u{00C5}"
        #expect(angstrom == aRing)
        #expect(Data(angstrom.utf8) != Data(aRing.utf8))
        #expect(try CashuProtocol.secretPointY(for: angstrom) != CashuProtocol.secretPointY(for: aRing))

        let v3DistinctJSON: [String: Any] = [
            "token": [[
                "mint": "https://mint.example.com",
                "proofs": [
                    ["amount": 4, "id": "009a1f293253e41e", "secret": angstrom, "C": "02c"],
                    ["amount": 8, "id": "009a1f293253e41e", "secret": aRing, "C": "02c"]
                ]
            ]]
        ]
        let v3Distinct = "cashuA" + base64URL(try JSONSerialization.data(withJSONObject: v3DistinctJSON))
        #expect(CashuTokenDecoder.decode(v3Distinct)?.amount == 12)
        #expect(CashuTokenDecoder.decode(v3Distinct, strict: true)?.amount == 12)

        let v3IdenticalJSON: [String: Any] = [
            "token": [[
                "mint": "https://mint.example.com",
                "proofs": [
                    ["amount": 4, "id": "009a1f293253e41e", "secret": angstrom, "C": "02c"],
                    ["amount": 8, "id": "009a1f293253e41e", "secret": angstrom, "C": "02c"]
                ]
            ]]
        ]
        let v3Identical = "cashuA" + base64URL(try JSONSerialization.data(withJSONObject: v3IdenticalJSON))
        #expect(CashuTokenDecoder.decode(v3Identical)?.amount == nil)
        #expect(CashuTokenDecoder.decode(v3Identical, strict: true) == nil)

        let validC = CBOREncode.bytes([0x02] + Array(repeating: 0xAB, count: 32))
        let angstromProof = CBOREncode.map([
            ("a", CBOREncode.uint(4)),
            ("s", CBOREncode.text(angstrom)),
            ("c", validC)
        ])
        let aRingProof = CBOREncode.map([
            ("a", CBOREncode.uint(8)),
            ("s", CBOREncode.text(aRing)),
            ("c", validC)
        ])
        let v4Distinct = "cashuB" + base64URL(Data(CBOREncode.map([
            ("m", CBOREncode.text("https://mint.example.com")),
            ("u", CBOREncode.text("sat")),
            ("t", CBOREncode.array([
                CBOREncode.map([
                    ("i", CBOREncode.bytes([0x00, 0xAD, 0x26, 0x8C])),
                    ("p", CBOREncode.array([angstromProof, aRingProof]))
                ])
            ]))
        ])))
        #expect(CashuTokenDecoder.decode(v4Distinct)?.amount == 12)
        #expect(CashuTokenDecoder.decode(v4Distinct, strict: true)?.amount == 12)

        let v4Identical = "cashuB" + base64URL(Data(CBOREncode.map([
            ("m", CBOREncode.text("https://mint.example.com")),
            ("u", CBOREncode.text("sat")),
            ("t", CBOREncode.array([
                CBOREncode.map([
                    ("i", CBOREncode.bytes([0x00, 0xAD, 0x26, 0x8C])),
                    ("p", CBOREncode.array([angstromProof, angstromProof]))
                ])
            ]))
        ])))
        #expect(CashuTokenDecoder.decode(v4Identical)?.amount == nil)
        #expect(CashuTokenDecoder.decode(v4Identical, strict: true) == nil)
    }

    @Test func v3SecretTrackingScopesPerMintWithoutDelimiterCollisionOrAmplification() throws {
        // Pipe characters across mint/secret boundaries must not collide across distinct mints.
        let delimiterJSON: [String: Any] = [
            "token": [
                ["mint": "https://mint.example/a|b", "proofs": [["amount": 4, "secret": "c"]]],
                ["mint": "https://mint.example/a", "proofs": [["amount": 8, "secret": "b|c"]]]
            ]
        ]
        let delimiterToken = "cashuA" + base64URL(try JSONSerialization.data(withJSONObject: delimiterJSON))
        #expect(CashuTokenDecoder.decode(delimiterToken)?.amount == 12)
        #expect(CashuTokenDecoder.decode(delimiterToken, strict: true)?.amount == 12)

        // A long mint URL paired with many distinct proofs stays O(payload) and decodes cleanly.
        let longMint = "https://mint.example.com/" + String(repeating: "p", count: 40_000)
        let proofs: [[String: Any]] = (0..<1_000).map { index in
            ["amount": 1, "secret": "s-\(index)"]
        }
        let longMintJSON: [String: Any] = [
            "token": [["mint": longMint, "proofs": proofs]]
        ]
        let longMintToken = "cashuA" + base64URL(try JSONSerialization.data(withJSONObject: longMintJSON))
        #expect(CashuTokenDecoder.decode(longMintToken)?.amount == 1_000)
        #expect(CashuTokenDecoder.decode(longMintToken, strict: true)?.amount == 1_000)
    }

    @Test func v3MissingUnitDefaultsToSatForDisplay() {
        let token = makeV3Token(entries: [("https://mint.example.com", [5])], unit: nil)
        let info = CashuTokenDecoder.decode(token)
        #expect(info?.unit == nil)
        #expect(info?.displayAmount == "5 sat")
    }

    @Test func explicitInvalidUnitNeverFallsBackToSat() {
        let validC = "02" + String(repeating: "ab", count: 32)
        // V3: non-alphanumeric, oversized, and non-string explicit units must never display as "sat".
        for unitJSON in [#""usd-cents""#, #""very_long_currency_unit""#, "123", "true"] {
            let json = #"{"token":[{"mint":"https://mint.example.com","proofs":[{"id":"009a1f293253e41e","amount":500,"secret":"s1","C":"\#(validC)"}]}],"unit":\#(unitJSON)}"#
            let token = "cashuA" + base64URL(Data(json.utf8))
            let display = CashuTokenDecoder.decode(token)
            #expect(display?.amount == nil, "V3 display fell back to sat for unit \(unitJSON)")
            #expect(display?.displayAmount == nil, "V3 displayAmount spoofed sat for unit \(unitJSON)")
            #expect(CashuTokenDecoder.decode(token, strict: true) == nil, "V3 strict accepted unit \(unitJSON)")
        }

        // V4: non-alphanumeric, oversized, and non-text explicit units must never display as "sat".
        let v4Proof = CBOREncode.map([
            ("a", CBOREncode.uint(500)),
            ("s", CBOREncode.text("s1")),
            ("c", CBOREncode.bytes([0x02] + Array(repeating: 0xAB, count: 32)))
        ])
        let v4Group = CBOREncode.map([
            ("i", CBOREncode.bytes([0x00, 0xAD, 0x26, 0x8C])),
            ("p", CBOREncode.array([v4Proof]))
        ])
        for unitCBOR in [
            CBOREncode.text("usd-cents"),
            CBOREncode.text("very_long_currency_unit"),
            CBOREncode.uint(123),
            [0xF5] // CBOR true
        ] {
            let payload = CBOREncode.map([
                ("m", CBOREncode.text("https://mint.example.com")),
                ("u", unitCBOR),
                ("t", CBOREncode.array([v4Group]))
            ])
            let token = "cashuB" + base64URL(Data(payload))
            let display = CashuTokenDecoder.decode(token)
            #expect(display?.amount == nil)
            #expect(display?.displayAmount == nil)
            #expect(CashuTokenDecoder.decode(token, strict: true) == nil)
        }
    }

    @Test func v3RejectsNonsenseAmounts() throws {
        // Negative or malformed proofs must not produce a misleading partial sum.
        let json: [String: Any] = [
            "token": [[
                "mint": "https://mint.example.com",
                "proofs": [
                    ["amount": -5, "id": "x", "secret": "s1", "C": "c"],
                    ["amount": 3, "id": "x", "secret": "s2", "C": "c"]
                ]
            ] as [String: Any]]
        ]
        let token = "cashuA" + base64URL(try JSONSerialization.data(withJSONObject: json))
        #expect(CashuTokenDecoder.decode(token)?.amount == nil)
        #expect(CashuTokenDecoder.decode(token, strict: true) == nil)
    }

    @Test func v3MemoIsSanitizedForDisplay() {
        let token = makeV3Token(
            entries: [("https://mint.example.com", [1])],
            memo: "line1\nline2\u{0007}" + String(repeating: "x", count: 300)
        )
        let memo = CashuTokenDecoder.decode(token)?.memo
        #expect(memo != nil)
        #expect(memo?.contains("\n") == false)
        #expect(memo?.contains("\u{0007}") == false)
        #expect((memo?.count ?? 0) <= 80)
    }

    // MARK: - V4 (CBOR) Decode

    @Test func v4DecodeValidToken() {
        let token = makeV4Token(memo: "Thank you", amounts: [1, 4, 16])
        let info = CashuTokenDecoder.decode(token)
        #expect(info?.version == "B")
        #expect(info?.amount == 21)
        #expect(info?.unit == "sat")
        #expect(info?.mintHost == "mint.example.com")
        #expect(info?.memo == "Thank you")
    }

    @Test func v4UnparseableCBORDegradesToGenericToken() {
        // Valid base64 payload, but not CBOR we can walk: still a token,
        // rendered as a generic chip with no amount.
        let token = "cashuB" + base64URL(Data([0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x01, 0x02]))
        let info = CashuTokenDecoder.decode(token)
        #expect(info?.version == "B")
        #expect(info?.amount == nil)
        #expect(info?.mintHost == nil)
    }

    // MARK: - Strict Mode (used by the /pay SEND path)

    @Test func strictAcceptsValidV3WithPositiveAmount() {
        let token = makeV3Token(entries: [("https://mint.example.com", [2, 8])])
        let info = CashuTokenDecoder.decode(token, strict: true)
        #expect(info?.version == "A")
        #expect(info?.amount == 10)
    }

    @Test func strictAcceptsValidDefiniteLengthV4() {
        let token = makeV4Token(amounts: [1, 4, 16])
        let info = CashuTokenDecoder.decode(token, strict: true)
        #expect(info?.version == "B")
        #expect(info?.amount == 21)
    }

    @Test func strictRejectsUnwalkableV4() {
        // Valid base64, but not CBOR we can walk: permissive mode returns a
        // generic chip, strict mode refuses it.
        let token = "cashuB" + base64URL(Data([0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x01, 0x02]))
        #expect(CashuTokenDecoder.decode(token)?.version == "B")
        #expect(CashuTokenDecoder.decode(token, strict: true) == nil)
    }

    @Test func strictRejectsTruncatedV4() {
        let token = makeV4Token(amounts: [1, 4, 16])
        // Lop off the tail of the base64 payload — CBOR can no longer be walked.
        let truncated = String(token.prefix(token.count - 12))
        #expect(CashuTokenDecoder.decode(truncated, strict: true) == nil)
    }

    @Test func strictRejectsAmountlessToken() throws {
        // A well-formed V3 token that carries no positive proof amount.
        let json: [String: Any] = [
            "token": [[
                "mint": "https://mint.example.com",
                "proofs": [["amount": 0, "id": "x", "secret": "s", "C": "c"] as [String: Any]]
            ] as [String: Any]]
        ]
        let token = "cashuA" + base64URL(try JSONSerialization.data(withJSONObject: json))
        #expect(CashuTokenDecoder.decode(token)?.amount == nil)
        #expect(CashuTokenDecoder.decode(token, strict: true) == nil)
    }

    // MARK: - URI Form and Normalization

    @Test func uriFormsDecode() {
        let token = makeV3Token(entries: [("https://mint.example.com", [7])])
        for wrapped in ["cashu:\(token)", "cashu://\(token)", "CASHU:\(token)"] {
            #expect(CashuTokenDecoder.bareToken(from: wrapped) == token, "failed for \(wrapped)")
            #expect(CashuTokenDecoder.decode(wrapped)?.amount == 7)
        }
    }

    @Test func percentEncodedURIDecodes() {
        let token = makeV3Token(entries: [("https://mint.example.com", [7])])
        let encoded = token.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        #expect(CashuTokenDecoder.decode("cashu:\(encoded)")?.amount == 7)
    }

    @Test func bareTokenRejectsNonTokens() {
        #expect(CashuTokenDecoder.bareToken(from: "hello world") == nil)
        #expect(CashuTokenDecoder.bareToken(from: "cashuC" + String(repeating: "a", count: 50)) == nil)
        #expect(CashuTokenDecoder.bareToken(from: "cashuA{not-base64!}") == nil)
        #expect(CashuTokenDecoder.bareToken(from: "cashuA") == nil) // too short
    }

    // MARK: - Adversarial Input (never crash, fail closed)

    @Test func truncatedTokensNeverCrash() {
        let v3 = makeV3Token(entries: [("https://mint.example.com", [1, 2, 4, 8])], memo: "memo")
        let v4 = makeV4Token(memo: "memo", amounts: [1, 2, 4, 8])
        for token in [v3, v4] {
            for length in stride(from: 0, to: token.count, by: 3) {
                _ = CashuTokenDecoder.decode(String(token.prefix(length)))
            }
        }
        // Truncating the payload must not produce a phantom V3 summary
        #expect(CashuTokenDecoder.decode(String(v3.prefix(v3.count - 10))) == nil)
    }

    @Test func garbagePayloadsNeverCrash() {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let length = Int.random(in: 0..<600, using: &rng)
            let junk = Data((0..<length).map { _ in UInt8.random(in: 0...255, using: &rng) })
            _ = CashuTokenDecoder.decode("cashuA" + base64URL(junk))
            _ = CashuTokenDecoder.decode("cashuB" + base64URL(junk))
        }
    }

    @Test func hugeInputIsRejectedQuickly() {
        let huge = "cashuA" + String(repeating: "Q", count: 500_000)
        #expect(CashuTokenDecoder.bareToken(from: huge) == nil)
        #expect(CashuTokenDecoder.decode(huge) == nil)
    }

    @Test func absurdAmountsFailClosed() throws {
        // Each proof exceeds the per-proof sanity cap: skipped, no amount.
        let perProofJSON: [String: Any] = [
            "token": [[
                "mint": "https://mint.example.com",
                "proofs": [["amount": Int64.max / 2, "id": "x", "secret": "s", "C": "c"] as [String: Any]]
            ] as [String: Any]]
        ]
        let perProofToken = "cashuA" + base64URL(try JSONSerialization.data(withJSONObject: perProofJSON))
        #expect(CashuTokenDecoder.decode(perProofToken)?.amount == nil)

        // Individually plausible proofs whose *sum* overflows the cap: the
        // token is nonsense, reject it entirely (never trap on the add).
        let sumJSON: [String: Any] = [
            "token": [[
                "mint": "https://mint.example.com",
                "proofs": (0..<3).map { index in
                    ["amount": 1_500_000_000_000_000, "id": "x", "secret": "s-\(index)", "C": "c"] as [String: Any]
                }
            ] as [String: Any]]
        ]
        let sumToken = "cashuA" + base64URL(try JSONSerialization.data(withJSONObject: sumJSON))
        #expect(CashuTokenDecoder.decode(sumToken) == nil)
    }

    @Test func deeplyNestedCBORIsBounded() {
        // 64 nested single-element arrays around an int: deeper than the
        // reader's depth cap, must fail cleanly.
        var payload = CBOREncode.uint(1)
        for _ in 0..<64 { payload = CBOREncode.array([payload]) }
        let token = "cashuB" + base64URL(Data(payload))
        let info = CashuTokenDecoder.decode(token)
        #expect(info?.amount == nil)
    }

    // MARK: - Ambiguous Numeric and CBOR Input

    @Test func v3RequiresIntegerTypedAmounts() {
        // Integral float/exponent spellings are deliberately refused too: their
        // NSNumber representation cannot distinguish them from rounded fractions.
        for amount in [
            "true", "1.0", "1e0", "1e2", "1.5", "1.0000000000000001",
            "2100000000000000.1", "2100000000000000.5", "2100000000000001",
            "9223372036854775807", "9223372036854775808", "18446744073709551617"
        ] {
            let json = "{\"token\":[{\"proofs\":[{\"amount\":\(amount)}]}]}"
            let token = "cashuA" + base64URL(Data(json.utf8))
            #expect(CashuTokenDecoder.decode(token)?.amount == nil)
            #expect(CashuTokenDecoder.decode(token, strict: true) == nil)
        }
    }

    @Test func v3AcceptsIntegerAmountBoundaries() throws {
        let validC = "02" + String(repeating: "ab", count: 32)
        for amount in [1, 255, 256, 2_100_000_000_000_000] {
            let json = #"{"token":[{"mint":"https://mint.example.com","proofs":[{"id":"009a1f293253e41e","amount":\#(amount),"secret":"s","C":"\#(validC)"}]}],"unit":"sat"}"#
            let token = "cashuA" + base64URL(Data(json.utf8))
            #expect(CashuTokenDecoder.decode(token)?.amount == amount)
            #expect(CashuTokenDecoder.decode(token, strict: true)?.amount == amount)
            #expect(try CashuProtocol.decodeTokens(from: token).first?.totalAmount == amount)
        }
    }

    @Test func v3WalletRejectsBooleanFloatAndRoundedAmounts() {
        let validC = "02" + String(repeating: "ab", count: 32)
        for amount in [
            "true", "1.0", "1e0", "1e2", "1.5", "1.0000000000000001",
            "2100000000000000.1", "2100000000000000.5", "2100000000000001",
            "9223372036854775807", "9223372036854775808", "18446744073709551617"
        ] {
            let json = #"{"token":[{"mint":"https://mint.example.com","proofs":[{"id":"009a1f293253e41e","amount":\#(amount),"secret":"s","C":"\#(validC)"}]}],"unit":"sat"}"#
            let token = "cashuA" + base64URL(Data(json.utf8))
            #expect(CashuTokenDecoder.decode(token)?.amount == nil, "chat display accepted \(amount)")
            #expect(CashuTokenDecoder.decode(token, strict: true) == nil, "chat strict accepted \(amount)")
            #expect(throws: Error.self, "wallet accepted \(amount)") {
                _ = try CashuProtocol.decodeTokens(from: token)
            }
        }
    }

    @Test func v4RejectsTrailingBytes() {
        let payload = makeV4Payload()
        for suffix in [[UInt8(0)], CBOREncode.map([])] {
            let malformed = "cashuB" + base64URL(payload + Data(suffix))
            #expect(CashuTokenDecoder.decode(malformed, strict: true) == nil)
            #expect(CashuTokenDecoder.decode(malformed)?.amount == nil)
        }
    }

    @Test func v4AcceptsByteDistinctExtensionKeys() throws {
        // Swift considers these keys canonically equivalent. CBOR compares their UTF-8 bytes.
        let payload = makeV4Payload(extensions: [
            ("\u{212B}", CBOREncode.uint(1)), ("\u{00C5}", CBOREncode.uint(2))
        ])
        let token = "cashuB" + base64URL(payload)

        #expect(CashuTokenDecoder.decode(token)?.amount == 5)
        #expect(CashuTokenDecoder.decode(token, strict: true)?.amount == 5)
        #expect(try CashuProtocol.decodeTokens(from: token).first?.totalAmount == 5)
    }

    @Test func base64URLPaddingIsValidatedConsistentlyAcrossChatAndWallet() throws {
        let validC = "02" + String(repeating: "ab", count: 32)
        // Choose secret lengths so payload.count % 3 hits 1 (unpadded mod 4 == 2, needs "==")
        // and 0 (unpadded mod 4 == 0, needs no padding).
        func v3Payload(secret: String) -> Data {
            Data(#"{"token":[{"mint":"https://mint.example.com","proofs":[{"id":"009a1f293253e41e","amount":7,"secret":"\#(secret)","C":"\#(validC)"}]}],"unit":"sat"}"#.utf8)
        }
        let mod2Secret = try #require(["s", "ss", "sss"].first { v3Payload(secret: $0).count % 3 == 1 })
        let mod0Secret = try #require(["s", "ss", "sss"].first { v3Payload(secret: $0).count % 3 == 0 })

        let unpaddedMod2 = base64URL(v3Payload(secret: mod2Secret))
        #expect(unpaddedMod2.count % 4 == 2)
        let unpaddedMod0 = base64URL(v3Payload(secret: mod0Secret))
        #expect(unpaddedMod0.count % 4 == 0)

        // Valid forms: unpadded and canonical RFC 4648 padded.
        for validBody in [unpaddedMod2, unpaddedMod2 + "==", unpaddedMod0] {
            let token = "cashuA" + validBody
            #expect(CashuTokenDecoder.decode(token)?.amount == 7)
            #expect(CashuTokenDecoder.decode(token, strict: true)?.amount == 7)
            #expect(try CashuProtocol.decodeTokens(from: token).first?.totalAmount == 7)
        }

        // Invalid forms: incomplete padding, excess padding, and embedded '='.
        let embeddedIdx = unpaddedMod0.index(unpaddedMod0.startIndex, offsetBy: 4)
        var embeddedBody = unpaddedMod0
        embeddedBody.replaceSubrange(embeddedIdx...embeddedIdx, with: "=")
        #expect(embeddedBody.count % 4 == 0)
        for invalidBody in [
            unpaddedMod2 + "=",
            unpaddedMod2 + "===",
            unpaddedMod2 + "====",
            unpaddedMod0 + "=",
            unpaddedMod0 + "==",
            unpaddedMod0 + "====",
            embeddedBody
        ] {
            let token = "cashuA" + invalidBody
            #expect(CashuTokenDecoder.decode(token) == nil, "chat display accepted \(invalidBody)")
            #expect(CashuTokenDecoder.decode(token, strict: true) == nil, "chat strict accepted \(invalidBody)")
            #expect(throws: CashuProtocolError.invalidToken, "wallet accepted \(invalidBody)") {
                _ = try CashuProtocol.decodeTokens(from: token)
            }
        }
    }

    @Test func v4RejectsDuplicateKeysAtEveryDepth() {
        let proof = CBOREncode.map([("a", CBOREncode.uint(1)), ("a", CBOREncode.uint(2))])
        let group = CBOREncode.map([("p", CBOREncode.array([proof]))])
        let duplicateProof = CBOREncode.map([("t", CBOREncode.array([group]))])
        let validProof = CBOREncode.map([("a", CBOREncode.uint(1))])
        let validGroup = CBOREncode.map([("p", CBOREncode.array([validProof]))])
        let duplicateRoot = CBOREncode.map([
            ("t", CBOREncode.array([validGroup])), ("t", CBOREncode.array([]))
        ])
        let duplicateGroup = CBOREncode.map([("t", CBOREncode.array([
            CBOREncode.map([("p", CBOREncode.array([validProof])), ("p", CBOREncode.array([]))])
        ]))])
        for payload in [duplicateProof, duplicateRoot, duplicateGroup] {
            let token = "cashuB" + base64URL(Data(payload))
            #expect(CashuTokenDecoder.decode(token, strict: true) == nil)
            #expect(CashuTokenDecoder.decode(token)?.amount == nil)
        }
    }

    @Test func v4RejectsMalformedUTF8EvenInUnknownFields() {
        let proof = CBOREncode.map([("a", CBOREncode.uint(1))])
        let group = CBOREncode.map([("p", CBOREncode.array([proof]))])
        let payload = CBOREncode.map([
            ("t", CBOREncode.array([group])), ("x", [0x61, 0xFF])
        ])
        let token = "cashuB" + base64URL(Data(payload))
        #expect(CashuTokenDecoder.decode(token, strict: true) == nil)
    }

    @Test func v4DoesNotUnwrapCBORTagsIntoProtocolFields() throws {
        let validC = CBOREncode.bytes([0x02] + Array(repeating: 0xAB, count: 32))
        let taggedAmountProof = CBOREncode.map([
            ("a", CBOREncode.tag(3, CBOREncode.uint(7))),
            ("s", CBOREncode.text("secret")),
            ("c", validC)
        ])
        let taggedKeyProof = CBOREncode.head(5, 3)
            + CBOREncode.tag(0, CBOREncode.text("a")) + CBOREncode.uint(7)
            + CBOREncode.text("s") + CBOREncode.text("secret")
            + CBOREncode.text("c") + validC
        for proof in [taggedAmountProof, taggedKeyProof] {
            let group = CBOREncode.map([
                ("i", CBOREncode.bytes([0x00, 0xAD, 0x26, 0x8C])),
                ("p", CBOREncode.array([proof]))
            ])
            let payload = CBOREncode.map([
                ("m", CBOREncode.text("https://mint.example.com")),
                ("u", CBOREncode.text("sat")),
                ("t", CBOREncode.array([group]))
            ])
            let token = "cashuB" + base64URL(Data(payload))
            #expect(CashuTokenDecoder.decode(token)?.amount == nil)
            #expect(CashuTokenDecoder.decode(token, strict: true) == nil)
            #expect(throws: Error.self) {
                _ = try CashuProtocol.decodeTokens(from: token)
            }
        }

        // Tagged unknown extensions remain tolerated when well-formed, and fail closed when invalid.
        let validTaggedExt = "cashuB" + base64URL(
            makeV4Payload(extensions: [("ext_ts", CBOREncode.tag(1, CBOREncode.uint(1_700_000_000)))])
        )
        #expect(CashuTokenDecoder.decode(validTaggedExt)?.amount == 5)
        #expect(CashuTokenDecoder.decode(validTaggedExt, strict: true)?.amount == 5)
        #expect(try CashuProtocol.decodeTokens(from: validTaggedExt).first?.totalAmount == 5)

        let badTaggedExt = "cashuB" + base64URL(
            makeV4Payload(extensions: [("ext_bad", CBOREncode.tag(0, [0x61, 0xFF]))])
        )
        #expect(CashuTokenDecoder.decode(badTaggedExt, strict: true) == nil)
        #expect(throws: CashuProtocolError.invalidToken) {
            _ = try CashuProtocol.decodeTokens(from: badTaggedExt)
        }
    }

    @Test func strictV3RejectsMalformedNeighboringProofs() {
        let valid = "{\"amount\":7}"
        for malformed in [
            "{}", "{\"amount\":true}", "{\"amount\":\"1\"}", "{\"amount\":0}",
            "{\"amount\":-1}", "{\"amount\":1.0}", "{\"amount\":1.0000000000000001}",
            "{\"amount\":2100000000000001}"
        ] {
            for proofs in ["\(valid),\(malformed)", "\(malformed),\(valid)"] {
                let json = "{\"token\":[{\"proofs\":[\(proofs)]}]}"
                let token = "cashuA" + base64URL(Data(json.utf8))
                #expect(CashuTokenDecoder.decode(token)?.amount == nil)
                #expect(CashuTokenDecoder.decode(token, strict: true) == nil)
            }
        }
    }

    @Test func strictV3RejectsMalformedNeighboringEntries() {
        let valid = "{\"proofs\":[{\"amount\":7}]}"
        for malformed in ["{}", "{\"proofs\":[]}", "{\"proofs\":1}", "{\"proofs\":[1]}"] {
            for entries in ["\(valid),\(malformed)", "\(malformed),\(valid)"] {
                let token = "cashuA" + base64URL(Data("{\"token\":[\(entries)]}".utf8))
                #expect(CashuTokenDecoder.decode(token)?.amount == nil)
                #expect(CashuTokenDecoder.decode(token, strict: true) == nil)
            }
        }
    }

    @Test func strictV4RejectsMalformedNeighboringProofs() {
        let valid = CBOREncode.map([("a", CBOREncode.uint(7))])
        let malformedProofs = [
            CBOREncode.map([]), CBOREncode.uint(1),
            CBOREncode.map([("a", [0xF5])]), CBOREncode.map([("a", [0x20])]),
            CBOREncode.map([("a", CBOREncode.text("1"))]),
            CBOREncode.map([("a", CBOREncode.uint(0))])
        ]
        for malformed in malformedProofs {
            for proofs in [[valid, malformed], [malformed, valid]] {
                let group = CBOREncode.map([("p", CBOREncode.array(proofs))])
                let payload = CBOREncode.map([("t", CBOREncode.array([group]))])
                let token = "cashuB" + base64URL(Data(payload))
                #expect(CashuTokenDecoder.decode(token)?.amount == nil)
                #expect(CashuTokenDecoder.decode(token, strict: true) == nil)
            }
        }
    }

    @Test func strictV4RejectsMalformedNeighboringGroups() {
        let proof = CBOREncode.map([("a", CBOREncode.uint(7))])
        let valid = CBOREncode.map([("p", CBOREncode.array([proof]))])
        let malformedGroups = [
            CBOREncode.uint(1), CBOREncode.map([]),
            CBOREncode.map([("p", CBOREncode.uint(1))]),
            CBOREncode.map([("p", CBOREncode.array([]))])
        ]
        for malformed in malformedGroups {
            for groups in [[valid, malformed], [malformed, valid]] {
                let payload = CBOREncode.map([("t", CBOREncode.array(groups))])
                let token = "cashuB" + base64URL(Data(payload))
                #expect(CashuTokenDecoder.decode(token)?.amount == nil)
                #expect(CashuTokenDecoder.decode(token, strict: true) == nil)
            }
        }
    }

    @Test func v4WalletRejectsMalformedNeighboringProofGroups() {
        let validProof = CBOREncode.map([
            ("a", CBOREncode.uint(7)),
            ("s", CBOREncode.text("secret")),
            ("c", CBOREncode.bytes([0x02] + Array(repeating: 0xAB, count: 32)))
        ])
        let validGroup = CBOREncode.map([
            ("i", CBOREncode.bytes([0x00, 0xAD, 0x26, 0x8C])),
            ("p", CBOREncode.array([validProof]))
        ])
        let otherKeyset = CBOREncode.bytes([0x00, 0xAD, 0x26, 0x8D])
        let malformedGroups = [
            CBOREncode.map([("i", otherKeyset)]),
            CBOREncode.map([("i", otherKeyset), ("p", CBOREncode.uint(1))]),
            CBOREncode.map([("i", otherKeyset), ("p", CBOREncode.array([]))])
        ]
        for malformed in malformedGroups {
            for groups in [[validGroup, malformed], [malformed, validGroup]] {
                let payload = CBOREncode.map([
                    ("m", CBOREncode.text("https://mint.example.com")),
                    ("u", CBOREncode.text("sat")),
                    ("t", CBOREncode.array(groups))
                ])
                let token = "cashuB" + base64URL(Data(payload))
                #expect(CashuTokenDecoder.decode(token, strict: true) == nil)
                #expect(throws: CashuProtocolError.invalidToken) {
                    _ = try CashuProtocol.decodeTokens(from: token)
                }
            }
        }
    }

    // MARK: - Detection Ranges (message scanning)

    @Test func detectionFindsWholeMessageToken() {
        let token = makeV3Token(entries: [("https://mint.example.com", [1])])
        #expect(token.extractCashuLinks() == [token])
    }

    @Test func detectionFindsEmbeddedAndURITokens() {
        let token = makeV3Token(entries: [("https://mint.example.com", [1])])
        let message = "here you go: cashu:\(token) enjoy!"
        // The regex matches the token embedded after the scheme
        #expect(message.extractCashuLinks() == [token])

        let embedded = "prefix \(token) suffix"
        #expect(embedded.extractCashuLinks() == [token])
    }

    @Test func detectionDeduplicatesRepeatedTokens() {
        let token = makeV3Token(entries: [("https://mint.example.com", [1])])
        let message = "\(token) and again \(token)"
        #expect(message.extractCashuLinks() == [token])
    }

    @Test func detectionIgnoresNonTokens() {
        #expect("just talking about cashu here".extractCashuLinks().isEmpty)
        #expect("cashuAshort".extractCashuLinks().isEmpty)
    }

    /// `-` is also punctuation. One typed right after a token is not part of
    /// it, and the token does not decode with it.
    @Test func detectionLeavesOutDashesTypedAfterAToken() throws {
        // Three secret lengths give the three base64url tail lengths.
        let v4Tokens = try (0..<3).map { extra in
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: "https://mint.example.com",
                unit: "sat",
                memo: nil,
                proofs: [CashuProof(
                    id: "00ad268c4d1f5826",
                    amount: 8,
                    secret: "secret" + String(repeating: "x", count: extra),
                    C: "02" + String(repeating: "ab", count: 32)
                )]
            ))
        }
        #expect(Set(v4Tokens.map { ($0.utf8.count - 6) % 4 }) == [0, 2, 3])
        let v3Token = makeV3Token(entries: [("https://mint.example.com", [8])])

        for token in v4Tokens + [v3Token] {
            for dashes in ["-", "--", "---", String(repeating: "-", count: 40)] {
                #expect(CashuTokenDecoder.decode(token + dashes)?.amount == nil)
                for message in [
                    "\(token)\(dashes)",
                    "\(token)\(dashes) thanks",
                    "cashu:\(token)\(dashes) enjoy!"
                ] {
                    #expect(message.extractCashuLinks() == [token], "\(message)")
                }
            }
        }
    }

    /// With no decodable token on either side of the dash, the match stays
    /// as it is.
    @Test func detectionKeepsTheDashWhenNothingDecodes() {
        let undecodable = "cashuB" + String(repeating: "x", count: 46) + "-"
        #expect("pay \(undecodable) now".extractCashuLinks() == [undecodable])
    }

    /// A token from bitchat's own V4 encoder whose text ends in `-`. With no
    /// DLEQ, the encoder ends the payload with the proof's `C` bytes, so when
    /// the payload is a whole number of 3-byte groups the last character is
    /// the low six bits of `C`'s last byte. `0x3E` is 62, which base64url
    /// writes as `-`. About one token in 192 ends this way.
    private func encodedV4TokenEndingInDash() throws -> String {
        // Lengthen the secret a byte at a time to reach a whole group.
        let candidates = try (0..<3).map { extra in
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: "https://mint.example.com",
                unit: "sat",
                memo: nil,
                proofs: [CashuProof(
                    id: "00ad268c4d1f5826",
                    amount: 8,
                    secret: "secret" + String(repeating: "x", count: extra),
                    C: "02" + String(repeating: "ab", count: 31) + "3e"
                )]
            ))
        }
        return try #require(candidates.first { $0.hasSuffix("-") })
    }

    @Test func detectionKeepsTheTrailingDashOfAToken() throws {
        let token = try encodedV4TokenEndingInDash()
        let truncated = String(token.dropLast())
        // The chip's amount and the Claim button both decode the token. One
        // character short, the chip has no amount and Claim fails.
        #expect(CashuTokenDecoder.decode(token)?.amount == 8)
        #expect(CashuTokenDecoder.decode(truncated)?.amount == nil)
        #expect(try CashuProtocol.decodeTokens(from: token).first?.totalAmount == 8)
        #expect(throws: CashuProtocolError.self) {
            _ = try CashuProtocol.decodeTokens(from: truncated)
        }

        for message in [
            token,
            "here you go: \(token)",
            "here you go: \(token).",
            "(\(token))",
            "cashu:\(token) enjoy!"
        ] {
            #expect(message.extractCashuLinks() == [token], "\(message)")
        }
    }
}
