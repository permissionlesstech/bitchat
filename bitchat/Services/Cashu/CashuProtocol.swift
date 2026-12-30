//
// CashuProtocol.swift
// bitchat
//
// Cashu NUT-00 (BDHKE blind signatures + V3/V4 token codec) and NUT-12
// (offline DLEQ proof verification) implemented over BitSecp256k1 + CryptoKit.
//
// Enables both offline bearer ecash over Bluetooth mesh and online mint swaps
// (NUT-03) over Tor without any third-party Cashu dependencies.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitSecp256k1
import CryptoKit
import Foundation
import Security

struct CashuDLEQ: Codable, Equatable, Sendable {
    let e: String // 64-hex scalar
    let s: String // 64-hex scalar
    let r: String? // optional 64-hex blinding factor (present in NUT-12 sent proofs)
}

struct CashuProof: Codable, Equatable, Hashable, Sendable {
    let id: String // keyset ID hex (e.g. "00ad268c4d1f5826")
    let amount: Int
    let secret: String
    let C: String // 66-hex compressed secp256k1 point
    let dleq: CashuDLEQ?

    init(id: String, amount: Int, secret: String, C: String, dleq: CashuDLEQ? = nil) {
        self.id = id
        self.amount = amount
        self.secret = secret
        self.C = C
        self.dleq = dleq
    }

    static func == (lhs: CashuProof, rhs: CashuProof) -> Bool {
        lhs.id == rhs.id
            && lhs.amount == rhs.amount
            && lhs.secret == rhs.secret
            && lhs.C.lowercased() == rhs.C.lowercased()
            && lhs.dleq == rhs.dleq
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(amount)
        hasher.combine(secret)
        hasher.combine(C.lowercased())
    }
}

struct CashuToken: Codable, Equatable, Sendable {
    let mintURL: String
    let unit: String
    let memo: String?
    let proofs: [CashuProof]

    var totalAmount: Int {
        var total = 0
        for proof in proofs {
            guard proof.amount > 0 else { continue }
            let (next, overflow) = total.addingReportingOverflow(proof.amount)
            total = overflow ? Int.max : next
        }
        return total
    }

    var mintHost: String? {
        URL(string: mintURL)?.host?.lowercased()
    }
}

struct CashuBlindedMessage: Codable, Equatable, Sendable {
    let amount: Int
    let id: String
    let B_: String // 66-hex compressed point
}

struct CashuBlindSignature: Codable, Equatable, Sendable {
    let amount: Int
    let id: String
    let C_: String // 66-hex compressed point
    let dleq: CashuDLEQ?
}

struct CashuBlindedDraft: Sendable {
    let message: CashuBlindedMessage
    let secret: String
    var blindingFactor: Data // 32-byte scalar r
}

enum CashuProtocolError: Error, Equatable, LocalizedError {
    case invalidToken
    case unsupportedTokenFormat
    case unsupportedSpendingCondition
    case invalidProofData
    case cryptographicFailure
    case invalidAmount
    case randomGenerationFailed

    var errorDescription: String? {
        switch self {
        case .invalidToken: return "Invalid Cashu token."
        case .unsupportedTokenFormat: return "Unsupported Cashu token format."
        case .unsupportedSpendingCondition: return "Locked Cashu tokens (P2PK/HTLC) are not supported."
        case .invalidProofData: return "Malformed proof cryptographic fields."
        case .cryptographicFailure: return "Cashu cryptographic operation failed."
        case .invalidAmount: return "Amount must be greater than zero."
        case .randomGenerationFailed: return "Secure random generation failed."
        }
    }
}

enum CashuProtocol {
    static let hashToCurveDomain = Data("Secp256k1_HashToCurve_Cashu_".utf8)
    static let maxProofsPerToken = 256

    /// Wipes sensitive byte buffers in place with `memset_s` before releasing them.
    static func zeroize(_ data: inout Data) {
        if !data.isEmpty {
            data.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress, raw.count > 0 {
                    _ = memset_s(base, raw.count, 0, raw.count)
                }
            }
        }
        data = Data()
    }

    /// Wipes sensitive byte arrays in place with `memset_s` before emptying them.
    static func zeroize(_ bytes: inout [UInt8]) {
        if !bytes.isEmpty {
            bytes.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress, raw.count > 0 {
                    _ = memset_s(base, raw.count, 0, raw.count)
                }
            }
        }
        bytes.removeAll(keepingCapacity: false)
    }

    /// Canonicalizes a Cashu mint base URL by trimming surrounding whitespace,
    /// lowercasing scheme and host, dropping a clearnet host's trailing DNS root
    /// dot, stripping default HTTP/HTTPS ports, and removing trailing slashes
    /// while preserving path case.
    static func canonicalMintURL(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return "" }
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme, !scheme.isEmpty,
              let host = components.host, !host.isEmpty else {
            return trimmed
        }
        let lowerScheme = scheme.lowercased()
        components.scheme = lowerScheme
        if let peHost = components.percentEncodedHost, !peHost.isEmpty {
            components.percentEncodedHost = droppingRootDot(fromLowercasedHost: peHost.lowercased())
        } else {
            components.host = droppingRootDot(fromLowercasedHost: host.lowercased())
        }
        if (lowerScheme == "https" && components.port == 443)
            || (lowerScheme == "http" && components.port == 80) {
            components.port = nil
        }
        var normalizedPath = components.percentEncodedPath
        while normalizedPath.hasSuffix("/") {
            normalizedPath.removeLast()
        }
        components.percentEncodedPath = normalizedPath
        var canonical = components.string ?? trimmed
        while canonical.hasSuffix("/") {
            canonical.removeLast()
        }
        return canonical
    }

    /// `mint.example.com.` and `mint.example.com` name the same server, and Arti
    /// refuses host names that end in a dot. A host ending in more than one dot is
    /// not a valid name, and `.onion.` is for `validatedMintBaseURL` to judge, so
    /// both stay as they are.
    private static func droppingRootDot(fromLowercasedHost host: String) -> String {
        guard host.hasSuffix(".") else { return host }
        let name = String(host.dropLast())
        guard !name.isEmpty,
              !name.hasSuffix("."),
              name != "onion",
              !name.hasSuffix(".onion") else {
            return host
        }
        return name
    }

    // MARK: - NUT-00 BDHKE

    /// Spec-exact NUT-00 `hash_to_curve(x)`:
    /// `msg_hash = SHA256(DOMAIN_SEPARATOR || x)`
    /// Iterate `counter: UInt32 = 0...` (little-endian 4 bytes), testing
    /// `0x02 || SHA256(msg_hash || counter_le)` as a compressed secp256k1 point.
    static func hashToCurve(_ message: Data) throws -> Data {
        var domainInput = Data(capacity: hashToCurveDomain.count + message.count)
        defer { zeroize(&domainInput) }
        domainInput.append(hashToCurveDomain)
        domainInput.append(message)
        var msgHash = Data(SHA256.hash(data: domainInput))
        defer { zeroize(&msgHash) }

        var candidate = Data(count: 33)
        candidate[0] = 0x02
        var preimage = Data(capacity: 36)
        defer { zeroize(&preimage) }
        preimage.append(msgHash)
        preimage.append(contentsOf: [0, 0, 0, 0])

        for counter in UInt32(0)..<UInt32(65_536) {
            preimage[32] = UInt8(counter & 0xFF)
            preimage[33] = UInt8((counter >> 8) & 0xFF)
            preimage[34] = UInt8((counter >> 16) & 0xFF)
            preimage[35] = UInt8((counter >> 24) & 0xFF)
            let digest = SHA256.hash(data: preimage)
            digest.withUnsafeBytes { ptr in
                candidate.replaceSubrange(1..<33, with: ptr)
            }
            if BitSecp256k1.isValidCompressedPublicKey(candidate) {
                return candidate
            }
        }
        throw CashuProtocolError.cryptographicFailure
    }

    /// Computes `Y = hash_to_curve(UTF8(secret))` (also used by NUT-07 `/v1/checkstate`).
    static func secretPointY(for secret: String) throws -> Data {
        var secretData = Data(secret.utf8)
        defer { zeroize(&secretData) }
        return try hashToCurve(secretData)
    }

    /// Step 1 (Alice): generates a fresh random secret (or uses supplied one) and
    /// blinding factor `r`, returning `B_ = Y + r*G`.
    static func blindMessage(
        amount: Int,
        keysetID: String,
        secret providedSecret: String? = nil,
        blindingFactor providedR: Data? = nil
    ) throws -> CashuBlindedDraft {
        guard amount > 0 else { throw CashuProtocolError.invalidAmount }

        let secret: String
        if let providedSecret {
            secret = providedSecret
        } else {
            var secretBytes = [UInt8](repeating: 0, count: 32)
            defer { zeroize(&secretBytes) }
            guard SecRandomCopyBytes(kSecRandomDefault, secretBytes.count, &secretBytes) == errSecSuccess else {
                throw CashuProtocolError.randomGenerationFailed
            }
            var secretData = Data(secretBytes)
            defer { zeroize(&secretData) }
            secret = secretData.hexEncodedString()
        }

        var r: Data
        let ownsR: Bool
        if let providedR {
            guard BitSecp256k1.isValidPrivateKey(providedR) else {
                throw CashuProtocolError.cryptographicFailure
            }
            r = providedR
            ownsR = false
        } else {
            r = try generateValidScalar()
            ownsR = true
        }

        do {
            let yPoint = try secretPointY(for: secret)
            let rG = try BitSecp256k1.publicKeyFromPrivateKey(r)
            let bPrime = try BitSecp256k1.publicKeyCombine([yPoint, rG])
            let msg = CashuBlindedMessage(
                amount: amount,
                id: keysetID,
                B_: bPrime.hexEncodedString()
            )
            return CashuBlindedDraft(message: msg, secret: secret, blindingFactor: r)
        } catch {
            if ownsR {
                zeroize(&r)
            }
            throw error
        }
    }

    /// Step 2 (Mint / test helper): signs a blinded message `B_` with mint secret `k`: `C_ = k * B_`.
    static func signBlindedMessage(B_: Data, mintPrivateKey: Data) throws -> Data {
        try BitSecp256k1.publicKeyTweakMul(B_, scalar: mintPrivateKey)
    }

    /// Step 3 (Alice): unblinds mint signature `C_` into proof point `C = C_ - r*K`.
    static func unblindSignature(
        C_: Data,
        blindingFactor r: Data,
        mintPublicKey K: Data
    ) throws -> Data {
        let rK = try BitSecp256k1.publicKeyTweakMul(K, scalar: r)
        let negRK = try BitSecp256k1.publicKeyNegate(rK)
        return try BitSecp256k1.publicKeyCombine([C_, negRK])
    }

    /// Verifies a proof when the mint private key is known (primarily for unit tests).
    static func verifyProofWithMintKey(secret: String, C: Data, mintPrivateKey: Data) throws -> Bool {
        let Y = try secretPointY(for: secret)
        let expectedC = try BitSecp256k1.publicKeyTweakMul(Y, scalar: mintPrivateKey)
        return expectedC == C
    }

    // MARK: - NUT-12 Offline DLEQ Verification

    /// Verifies a NUT-12 DLEQ proof on a received `CashuProof` completely offline
    /// against the mint's cached public key `K` for `(proof.id, proof.amount)`:
    /// - `C' = C + r*K` (if `r` is included, or directly on `(Y, C)` if `r == nil`)
    /// - `R1 = s*G - e*K`
    /// Returns `true` when `secret` is a Cashu NUT-10 structured spending-condition
    /// secret (`["<kind>", { ... }]`, such as NUT-11 P2PK or NUT-14 HTLC).
    /// BitChat only supports plain bearer proofs without witness signing/redemption.
    static func isNUT10SpendingConditionSecret(_ secret: String) -> Bool {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "[",
              let data = trimmed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [Any],
              json.count >= 2,
              let kind = json[0] as? String,
              !kind.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              json[1] is [String: Any] else {
            return false
        }
        return true
    }

    /// - `R2 = s*Y - e*C`
    /// - `e == SHA256(hex(R1) || hex(R2) || hex(K) || hex(C))` (per NUT-12)
    static func verifyDLEQ(proof: CashuProof, mintPublicKey K: Data) -> Bool {
        guard !isNUT10SpendingConditionSecret(proof.secret),
              let dleq = proof.dleq,
              let eData = Data(hexString: dleq.e), eData.count == 32,
              let sData = Data(hexString: dleq.s), sData.count == 32,
              let cData = Data(hexString: proof.C), cData.count == 33,
              BitSecp256k1.isValidCompressedPublicKey(K),
              BitSecp256k1.isValidCompressedPublicKey(cData),
              let yPoint = try? secretPointY(for: proof.secret) else {
            return false
        }

        // Per NUT-12 Alice-to-Carol verification with blinding factor `r`:
        // Reconstruct B_ = Y + r*G and C_ = C + r*K, then verify the mint's DLEQ on (B_, C_, K).
        // Fail closed when `dleq.r` is present (`!= nil`) yet malformed or not a valid scalar,
        // rather than silently falling back to the `r == nil` path.
        let point1: Data
        let point2: Data
        if let rHex = dleq.r {
            guard var rData = Data(hexString: rHex) else {
                return false
            }
            defer { zeroize(&rData) }
            guard rData.count == 32,
                  BitSecp256k1.isValidPrivateKey(rData),
                  let rG = try? BitSecp256k1.publicKeyFromPrivateKey(rData),
                  let bPrime = try? BitSecp256k1.publicKeyCombine([yPoint, rG]),
                  let rK = try? BitSecp256k1.publicKeyTweakMul(K, scalar: rData),
                  let cPrime = try? BitSecp256k1.publicKeyCombine([cData, rK]) else {
                return false
            }
            point1 = bPrime
            point2 = cPrime
        } else {
            point1 = yPoint
            point2 = cData
        }

        guard let sG = try? BitSecp256k1.publicKeyFromPrivateKey(sData),
              let eK = try? BitSecp256k1.publicKeyTweakMul(K, scalar: eData),
              let negEK = try? BitSecp256k1.publicKeyNegate(eK),
              let r1 = try? BitSecp256k1.publicKeyCombine([sG, negEK]),
              let sP1 = try? BitSecp256k1.publicKeyTweakMul(point1, scalar: sData),
              let eP2 = try? BitSecp256k1.publicKeyTweakMul(point2, scalar: eData),
              let negEP2 = try? BitSecp256k1.publicKeyNegate(eP2),
              let r2 = try? BitSecp256k1.publicKeyCombine([sP1, negEP2]) else {
            return false
        }

        // NUT-12 hash_e: SHA256(hex(uncompressed(R1)) || hex(uncompressed(R2)) || hex(uncompressed(K)) || hex(uncompressed(C_)))
        guard let r1Uncompressed = try? BitSecp256k1.publicKeyUncompressed(r1),
              let r2Uncompressed = try? BitSecp256k1.publicKeyUncompressed(r2),
              let kUncompressed = try? BitSecp256k1.publicKeyUncompressed(K),
              let p2Uncompressed = try? BitSecp256k1.publicKeyUncompressed(point2) else {
            return false
        }
        let hashInput = r1Uncompressed.hexEncodedString()
            + r2Uncompressed.hexEncodedString()
            + kUncompressed.hexEncodedString()
            + p2Uncompressed.hexEncodedString()
        let expectedE = Data(SHA256.hash(data: Data(hashInput.utf8)))
        return expectedE == eData
    }

    /// Generates a NUT-12 DLEQ proof for `(B_, C_ = k*B_, K = k*G)` (used in unit tests).
    static func createDLEQProof(
        B_: Data,
        C_: Data,
        mintPrivateKey k: Data,
        nonce providedP: Data? = nil,
        blindingFactor r: Data? = nil
    ) throws -> CashuDLEQ {
        let K = try BitSecp256k1.publicKeyFromPrivateKey(k)
        var p: Data
        let ownsP: Bool
        if let providedP {
            p = providedP
            ownsP = false
        } else {
            p = try generateValidScalar()
            ownsP = true
        }
        defer {
            if ownsP {
                zeroize(&p)
            }
        }
        let r1 = try BitSecp256k1.publicKeyFromPrivateKey(p)
        let r2 = try BitSecp256k1.publicKeyTweakMul(B_, scalar: p)

        let r1Uncompressed = try BitSecp256k1.publicKeyUncompressed(r1)
        let r2Uncompressed = try BitSecp256k1.publicKeyUncompressed(r2)
        let kUncompressed = try BitSecp256k1.publicKeyUncompressed(K)
        let cPrimeUncompressed = try BitSecp256k1.publicKeyUncompressed(C_)
        let hashInput = r1Uncompressed.hexEncodedString()
            + r2Uncompressed.hexEncodedString()
            + kUncompressed.hexEncodedString()
            + cPrimeUncompressed.hexEncodedString()
        let e = Data(SHA256.hash(data: Data(hashInput.utf8)))
        var ek = try BitSecp256k1.privateKeyTweakMul(k, tweak: e)
        defer { zeroize(&ek) }
        var s = try BitSecp256k1.privateKeyTweakAdd(p, tweak: ek)
        defer { zeroize(&s) }
        return CashuDLEQ(
            e: e.hexEncodedString(),
            s: s.hexEncodedString(),
            r: r?.hexEncodedString()
        )
    }

    // MARK: - Power-of-2 Denomination Splitting

    /// Decomposes a positive integer into Cashu power-of-2 proof amounts (ascending).
    static func splitAmountToDenominations(_ amount: Int) -> [Int] {
        guard amount > 0 else { return [] }
        var result: [Int] = []
        var value = amount
        var bit = 1
        while value > 0 {
            if (value & 1) != 0 {
                result.append(bit)
            }
            value >>= 1
            bit <<= 1
        }
        return result
    }

    // MARK: - Full V3 (`cashuA`) & V4 (`cashuB`) Token Decode & Encode

    /// Decodes a V3 (`cashuA`) or V4 (`cashuB`) token string (or `cashu:` URI)
    /// into full cryptographic `CashuToken` records (one per mint entry in V3, one in V4).
    static func decodeTokens(from raw: String) throws -> [CashuToken] {
        guard let bare = CashuTokenDecoder.bareToken(from: raw) else {
            throw CashuProtocolError.invalidToken
        }
        let body = String(bare.dropFirst(6))
        guard var data = CashuTokenDecoder.decodeBase64URL(body) else {
            throw CashuProtocolError.invalidToken
        }
        defer { zeroize(&data) }
        if bare.hasPrefix("cashuA") {
            return try decodeV3JSON(data)
        } else if bare.hasPrefix("cashuB") {
            return [try decodeV4CBOR(data)]
        }
        throw CashuProtocolError.unsupportedTokenFormat
    }

    /// Encodes a `CashuToken` into compact **V4 (`cashuB...`)** CBOR format.
    static func encodeV4Token(_ token: CashuToken) throws -> String {
        let canonicalMint = canonicalMintURL(token.mintURL)
        guard !canonicalMint.isEmpty, !token.proofs.isEmpty, token.proofs.count <= maxProofsPerToken else {
            throw CashuProtocolError.invalidToken
        }
        var groupedByKeyset: [String: [CashuProof]] = [:]
        var keysetOrder: [String] = []
        for proof in token.proofs {
            if groupedByKeyset[proof.id] == nil {
                keysetOrder.append(proof.id)
            }
            groupedByKeyset[proof.id, default: []].append(proof)
        }

        let nonEmptyMemo = token.memo.flatMap { $0.isEmpty ? nil : $0 }
        var cbor = CBORWriter()
        defer { zeroize(&cbor.data) }
        let pairCount = 3 + (nonEmptyMemo != nil ? 1 : 0)
        cbor.writeMapHeader(count: pairCount)

        // "m": mint URL
        cbor.writeText("m")
        cbor.writeText(canonicalMint)

        // "u": unit
        cbor.writeText("u")
        cbor.writeText(token.unit)

        // "d": optional memo
        if let memo = nonEmptyMemo {
            cbor.writeText("d")
            cbor.writeText(memo)
        }

        // "t": array of token-entry maps { "i": bstr(keysetID), "p": [ { "a": uint, "s": tstr, "c": bstr(33), "d"?: dleq } ] }
        cbor.writeText("t")
        cbor.writeArrayHeader(count: keysetOrder.count)
        for keysetID in keysetOrder {
            guard let idBytes = Data(hexString: keysetID), !idBytes.isEmpty else {
                throw CashuProtocolError.invalidProofData
            }
            let proofs = groupedByKeyset[keysetID] ?? []
            cbor.writeMapHeader(count: 2)
            cbor.writeText("i")
            cbor.writeBytes(idBytes)
            cbor.writeText("p")
            cbor.writeArrayHeader(count: proofs.count)
            for proof in proofs {
                guard proof.amount > 0,
                      let cBytes = Data(hexString: proof.C), cBytes.count == 33 else {
                    throw CashuProtocolError.invalidProofData
                }
                // Pre-decode optional DLEQ hex bytes BEFORE emitting the proof/DLEQ CBOR
                // map headers so declared pair counts always match emitted key-value pairs.
                var encodedDLEQ: (e: Data, s: Data, r: Data?)? = proof.dleq.flatMap { dleq in
                    guard let eBytes = Data(hexString: dleq.e), !eBytes.isEmpty,
                          let sBytes = Data(hexString: dleq.s), !sBytes.isEmpty else {
                        return nil
                    }
                    let rBytes = dleq.r.flatMap { rHex -> Data? in
                        guard let decoded = Data(hexString: rHex), !decoded.isEmpty else { return nil }
                        return decoded
                    }
                    return (eBytes, sBytes, rBytes)
                }
                defer {
                    if var rBytes = encodedDLEQ?.r {
                        encodedDLEQ?.r = nil
                        zeroize(&rBytes)
                    }
                }
                cbor.writeMapHeader(count: encodedDLEQ != nil ? 4 : 3)
                cbor.writeText("a")
                cbor.writeUInt(UInt64(proof.amount))
                cbor.writeText("s")
                cbor.writeText(proof.secret)
                cbor.writeText("c")
                cbor.writeBytes(cBytes)
                if let encodedDLEQ {
                    cbor.writeText("d")
                    let dleqFields = encodedDLEQ.r != nil ? 3 : 2
                    cbor.writeMapHeader(count: dleqFields)
                    cbor.writeText("e")
                    cbor.writeBytes(encodedDLEQ.e)
                    cbor.writeText("s")
                    cbor.writeBytes(encodedDLEQ.s)
                    if let rBytes = encodedDLEQ.r {
                        cbor.writeText("r")
                        cbor.writeBytes(rBytes)
                    }
                }
            }
        }

        return "cashuB" + Base64URLCoding.encode(cbor.data)
    }

    /// Encodes a `CashuToken` into **V3 (`cashuA...`)** JSON format for broad external-wallet compatibility.
    static func encodeV3Token(_ token: CashuToken) throws -> String {
        let canonicalMint = canonicalMintURL(token.mintURL)
        guard !canonicalMint.isEmpty, !token.proofs.isEmpty, token.proofs.count <= maxProofsPerToken else {
            throw CashuProtocolError.invalidToken
        }
        var root: [String: Any] = [
            "token": [[
                "mint": canonicalMint,
                "proofs": token.proofs.map { proof -> [String: Any] in
                    var dict: [String: Any] = [
                        "id": proof.id,
                        "amount": proof.amount,
                        "secret": proof.secret,
                        "C": proof.C
                    ]
                    if let dleq = proof.dleq,
                       let eBytes = Data(hexString: dleq.e), !eBytes.isEmpty,
                       let sBytes = Data(hexString: dleq.s), !sBytes.isEmpty {
                        var dleqDict: [String: Any] = [
                            "e": eBytes.hexEncodedString(),
                            "s": sBytes.hexEncodedString()
                        ]
                        if let r = dleq.r, var rBytes = Data(hexString: r), !rBytes.isEmpty {
                            defer { zeroize(&rBytes) }
                            dleqDict["r"] = rBytes.hexEncodedString()
                        }
                        dict["dleq"] = dleqDict
                    }
                    return dict
                }
            ]],
            "unit": token.unit
        ]
        if let memo = token.memo, !memo.isEmpty {
            root["memo"] = memo
        }
        var jsonData = try JSONSerialization.data(withJSONObject: root, options: [.withoutEscapingSlashes])
        defer { zeroize(&jsonData) }
        return "cashuA" + Base64URLCoding.encode(jsonData)
    }

    // MARK: - V3 & V4 Decoders

    private static let maxAggregateTokenAmount: Int = 2_100_000_000_000_000

    private static func decodeV3JSON(_ data: Data) throws -> [CashuToken] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["token"] as? [[String: Any]], !entries.isEmpty else {
            throw CashuProtocolError.invalidToken
        }
        let unit = (root["unit"] as? String)?.trimmedOrNilIfEmpty ?? "sat"
        let memo = (root["memo"] as? String)?.trimmedOrNilIfEmpty
        var tokens: [CashuToken] = []
        var totalProofs = 0
        var aggregateAmount = 0

        for entry in entries {
            guard let rawMint = (entry["mint"] as? String)?.trimmedOrNilIfEmpty else {
                throw CashuProtocolError.invalidToken
            }
            let mintURL = canonicalMintURL(rawMint)
            guard !mintURL.isEmpty,
                  let rawProofs = entry["proofs"] as? [[String: Any]], !rawProofs.isEmpty else {
                throw CashuProtocolError.invalidToken
            }
            var proofs: [CashuProof] = []
            for raw in rawProofs {
                totalProofs += 1
                guard totalProofs <= maxProofsPerToken else {
                    throw CashuProtocolError.invalidToken
                }
                guard let id = raw["id"] as? String, !id.isEmpty,
                      let parsedAmount = CashuTokenDecoder.parseJSONIntegerAmount(raw["amount"]),
                      let amount = Int(exactly: parsedAmount),
                      let secret = raw["secret"] as? String, !secret.isEmpty,
                      let cHex = raw["C"] as? String, Data(hexString: cHex)?.count == 33 else {
                    throw CashuProtocolError.invalidProofData
                }
                if isNUT10SpendingConditionSecret(secret)
                    || (raw["witness"] != nil && !(raw["witness"] is NSNull)) {
                    throw CashuProtocolError.unsupportedSpendingCondition
                }
                let (nextTotal, overflow) = aggregateAmount.addingReportingOverflow(amount)
                guard !overflow, nextTotal <= maxAggregateTokenAmount else {
                    throw CashuProtocolError.invalidToken
                }
                aggregateAmount = nextTotal
                var dleq: CashuDLEQ?
                if let dleqDict = raw["dleq"] as? [String: Any],
                   let e = dleqDict["e"] as? String, let eData = Data(hexString: e), !eData.isEmpty,
                   let s = dleqDict["s"] as? String, let sData = Data(hexString: s), !sData.isEmpty {
                    let rHex = (dleqDict["r"] as? String).flatMap { rawR -> String? in
                        guard let rData = Data(hexString: rawR), !rData.isEmpty else { return nil }
                        return rData.hexEncodedString()
                    }
                    dleq = CashuDLEQ(e: eData.hexEncodedString(), s: sData.hexEncodedString(), r: rHex)
                }
                proofs.append(CashuProof(id: id, amount: amount, secret: secret, C: cHex.lowercased(), dleq: dleq))
            }
            tokens.append(CashuToken(mintURL: mintURL, unit: unit, memo: memo, proofs: proofs))
        }
        return tokens
    }

    private static func decodeV4CBOR(_ data: Data) throws -> CashuToken {
        var reader = CashuCBORReader(data: data, mode: .wallet)
        guard case .map(let pairs)? = reader.readCompleteValue() else {
            throw CashuProtocolError.invalidToken
        }

        var mintURL: String?
        var unit = "sat"
        var memo: String?
        var proofs: [CashuProof] = []
        var aggregateAmount = 0

        for (k, v) in pairs {
            guard case .text(let key, _) = k else { continue }
            switch key {
            case "m":
                if case .text(let m, _) = v {
                    let canonical = canonicalMintURL(m)
                    mintURL = canonical.isEmpty ? nil : canonical
                }
            case "u":
                if case .text(let u, _) = v, let cleaned = u.trimmedOrNilIfEmpty { unit = cleaned }
            case "d":
                if case .text(let d, _) = v { memo = d.trimmedOrNilIfEmpty }
            case "t":
                guard case .array(let entries) = v else { throw CashuProtocolError.invalidToken }
                for entry in entries {
                    guard case .map(let entryPairs) = entry else { throw CashuProtocolError.invalidToken }
                    var keysetID: String?
                    var rawProofs: [CashuCBORReader.Value]?
                    for (ek, ev) in entryPairs {
                        guard case .text(let eKey, _) = ek else { continue }
                        if eKey == "i" {
                            if case .bytes(let b) = ev { keysetID = b.hexEncodedString() }
                            else if case .text(let t, _) = ev { keysetID = t }
                        } else if eKey == "p" {
                            guard case .array(let pArr) = ev else { throw CashuProtocolError.invalidToken }
                            rawProofs = pArr
                        }
                    }
                    guard let keysetID, !keysetID.isEmpty else { throw CashuProtocolError.invalidProofData }
                    guard let rawProofs, !rawProofs.isEmpty else { throw CashuProtocolError.invalidToken }
                    for rp in rawProofs {
                        guard proofs.count < maxProofsPerToken,
                              case .map(let pPairs) = rp else { throw CashuProtocolError.invalidProofData }
                        var amount: Int?
                        var secret: String?
                        var cHex: String?
                        var dleq: CashuDLEQ?
                        var hasWitness = false
                        for (pk, pv) in pPairs {
                            guard case .text(let pKey, _) = pk else { continue }
                            switch pKey {
                            case "a":
                                if case .uint(let u) = pv, u > 0, u <= UInt64(maxAggregateTokenAmount) { amount = Int(u) }
                            case "s":
                                if case .text(let s, _) = pv { secret = s }
                            case "c":
                                if case .bytes(let c) = pv, c.count == 33 { cHex = c.hexEncodedString() }
                                else if case .text(let c, _) = pv, Data(hexString: c)?.count == 33 { cHex = c.lowercased() }
                            case "w":
                                if case .other = pv {
                                    break
                                }
                                hasWitness = true
                            case "d":
                                if case .map(let dPairs) = pv {
                                    var eHex: String?
                                    var sHex: String?
                                    var rHex: String?
                                    for (dk, dv) in dPairs {
                                        guard case .text(let dKey, _) = dk else { continue }
                                        let hexVal: String?
                                        switch dv {
                                        case .bytes(let b) where !b.isEmpty:
                                            hexVal = b.hexEncodedString()
                                        case .text(let t, _):
                                            if let b = Data(hexString: t), !b.isEmpty {
                                                hexVal = b.hexEncodedString()
                                            } else {
                                                hexVal = nil
                                            }
                                        default:
                                            hexVal = nil
                                        }
                                        if dKey == "e" { eHex = hexVal }
                                        else if dKey == "s" { sHex = hexVal }
                                        else if dKey == "r" { rHex = hexVal }
                                    }
                                    if let eHex, let sHex {
                                        dleq = CashuDLEQ(e: eHex, s: sHex, r: rHex)
                                    }
                                }
                            default:
                                break
                            }
                        }
                        guard let amount, let secret, !secret.isEmpty, let cHex else {
                            throw CashuProtocolError.invalidProofData
                        }
                        if hasWitness || isNUT10SpendingConditionSecret(secret) {
                            throw CashuProtocolError.unsupportedSpendingCondition
                        }
                        let (nextTotal, overflow) = aggregateAmount.addingReportingOverflow(amount)
                        guard !overflow, nextTotal <= maxAggregateTokenAmount else {
                            throw CashuProtocolError.invalidToken
                        }
                        aggregateAmount = nextTotal
                        proofs.append(CashuProof(id: keysetID, amount: amount, secret: secret, C: cHex, dleq: dleq))
                    }
                }
            default:
                break
            }
        }

        guard let mintURL, !proofs.isEmpty else {
            throw CashuProtocolError.invalidToken
        }
        return CashuToken(mintURL: mintURL, unit: unit, memo: memo, proofs: proofs)
    }

    private static func generateValidScalar() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        defer { zeroize(&bytes) }
        for _ in 0..<16 {
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
                throw CashuProtocolError.randomGenerationFailed
            }
            var data = Data(bytes)
            if BitSecp256k1.isValidPrivateKey(data) {
                return data
            }
            zeroize(&data)
        }
        throw CashuProtocolError.cryptographicFailure
    }
}

// MARK: - CBOR Writer (RFC 8949 definite-length)

private struct CBORWriter {
    var data = Data()

    mutating func writeUInt(_ value: UInt64) {
        writeHeader(major: 0, value: value)
    }

    mutating func writeBytes(_ bytes: Data) {
        writeHeader(major: 2, value: UInt64(bytes.count))
        data.append(bytes)
    }

    mutating func writeText(_ string: String) {
        let utf8 = Data(string.utf8)
        writeHeader(major: 3, value: UInt64(utf8.count))
        data.append(utf8)
    }

    mutating func writeArrayHeader(count: Int) {
        writeHeader(major: 4, value: UInt64(count))
    }

    mutating func writeMapHeader(count: Int) {
        writeHeader(major: 5, value: UInt64(count))
    }

    private mutating func writeHeader(major: UInt8, value: UInt64) {
        let prefix = major << 5
        if value < 24 {
            data.append(prefix | UInt8(value))
        } else if value <= UInt64(UInt8.max) {
            data.append(prefix | 24)
            data.append(UInt8(value))
        } else if value <= UInt64(UInt16.max) {
            data.append(prefix | 25)
            data.append(UInt8((value >> 8) & 0xFF))
            data.append(UInt8(value & 0xFF))
        } else if value <= UInt64(UInt32.max) {
            data.append(prefix | 26)
            for shift in stride(from: 24, through: 0, by: -8) {
                data.append(UInt8((value >> shift) & 0xFF))
            }
        } else {
            data.append(prefix | 27)
            for shift in stride(from: 56, through: 0, by: -8) {
                data.append(UInt8((value >> shift) & 0xFF))
            }
        }
    }
}
