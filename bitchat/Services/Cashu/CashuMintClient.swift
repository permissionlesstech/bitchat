//
// CashuMintClient.swift
// bitchat
//
// Tor-routed, fail-closed HTTP client for Cashu mints implementing:
// - NUT-01 (`GET /v1/keys/{id}`)
// - NUT-02 (`GET /v1/keysets`)
// - NUT-03 (`POST /v1/swap`)
// - NUT-07 (`POST /v1/checkstate`)
//
// Never makes clearnet requests when Tor is enabled or network activation is off.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitLogger
import BitSecp256k1
import CryptoKit
import Foundation
import Synchronization
import Tor

struct CashuKeysetInfo: Codable, Equatable, Sendable {
    /// Upper bound on NUT-02 `input_fee_ppk` (parts per thousand per input proof:
    /// 10_000 ppk = 10 base units per proof). Rejects misconfigured or predatory
    /// mints that advertise extreme per-proof fee rates or overflow traps.
    static let maxInputFeePPK = 10_000

    let id: String
    let unit: String
    let active: Bool
    /// NUT-02 input fee in parts-per-thousand (`input_fee_ppk`); defaults to `0`.
    let inputFeePPK: Int

    enum CodingKeys: String, CodingKey {
        case id, unit, active
        case inputFeePPK = "input_fee_ppk"
    }

    init(id: String, unit: String, active: Bool, inputFeePPK: Int = 0) {
        self.id = id
        self.unit = unit
        self.active = active
        self.inputFeePPK = min(Self.maxInputFeePPK, max(0, inputFeePPK))
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        unit = try c.decode(String.self, forKey: .unit)
        active = try c.decode(Bool.self, forKey: .active)
        let rawFee = try c.decodeIfPresent(Int.self, forKey: .inputFeePPK) ?? 0
        guard rawFee <= Self.maxInputFeePPK else {
            throw DecodingError.dataCorruptedError(
                forKey: .inputFeePPK,
                in: c,
                debugDescription: "input_fee_ppk exceeds maximum allowed bound (\(Self.maxInputFeePPK))"
            )
        }
        inputFeePPK = max(0, rawFee)
    }
}

enum CashuProofState: String, Codable, Equatable, Sendable {
    case unspent = "UNSPENT"
    case pending = "PENDING"
    case spent = "SPENT"
}

enum CashuMintError: Error, Equatable, LocalizedError {
    case networkDisabled
    case torUnavailable
    case invalidMintURL
    case httpError(Int)
    case invalidResponse
    /// The mint's keyset has no key for an amount the swap has to produce.
    case unsupportedAmount
    case responseTooLarge
    case mintRejected(String)

    var errorDescription: String? {
        switch self {
        case .networkDisabled: return "Network access is currently disabled."
        case .torUnavailable: return "Tor is not ready yet. Try again shortly."
        case .invalidMintURL: return "Invalid or disallowed mint URL."
        case .httpError(let code): return "Mint returned HTTP \(code)."
        case .invalidResponse: return "Mint returned an unreadable response."
        case .unsupportedAmount: return "Mint does not support this amount."
        case .responseTooLarge: return "Mint response exceeded safety limit."
        case .mintRejected(let detail): return detail
        }
    }
}

/// Metadata cryptographically committed into a complete NUT-02 v2 keyset ID.
struct CashuVerifiedV2Keyset: Equatable, Sendable {
    let id: String
    let unit: String
    let inputFeePPK: Int
}

struct CashuFetchedKeyset: Equatable, Sendable {
    let keys: [Int: String]
    let unit: String?
    /// V1 authenticates the order of the keys but omits their amount labels.
    let verifiedV2: CashuVerifiedV2Keyset?

    init(
        keys: [Int: String],
        unit: String? = nil,
        verifiedV2: CashuVerifiedV2Keyset? = nil
    ) {
        self.keys = keys
        self.unit = unit
        self.verifiedV2 = verifiedV2
    }
}

protocol CashuMintClientProtocol: Sendable {
    func fetchKeysets(mintURL: String) async throws -> [CashuKeysetInfo]
    func fetchKeys(mintURL: String, keysetID: String) async throws -> [Int: String]
    func fetchKeysetKeys(mintURL: String, keysetID: String) async throws -> CashuFetchedKeyset
    func swap(mintURL: String, inputs: [CashuProof], outputs: [CashuBlindedMessage]) async throws -> [CashuBlindSignature]
    func checkStates(mintURL: String, ys: [String]) async throws -> [String: CashuProofState]
    func restore(mintURL: String, outputs: [CashuBlindedMessage]) async throws -> [(CashuBlindedMessage, CashuBlindSignature)]
}

extension CashuMintClientProtocol {
    func fetchKeysetKeys(mintURL: String, keysetID: String) async throws -> CashuFetchedKeyset {
        CashuFetchedKeyset(keys: try await fetchKeys(mintURL: mintURL, keysetID: keysetID), unit: nil)
    }

    func restore(mintURL: String, outputs: [CashuBlindedMessage]) async throws -> [(CashuBlindedMessage, CashuBlindSignature)] {
        []
    }
}

final class CashuMintClient: CashuMintClientProtocol, Sendable {
    struct Dependencies: Sendable {
        var isNetworkActivationAllowed: @Sendable () async -> Bool
        var isTorEnabled: @Sendable () -> Bool
        var awaitTorReady: @Sendable () async -> Bool
        var performRequest: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

        static let live = Dependencies(
            isNetworkActivationAllowed: {
                await MainActor.run { NetworkActivationService.shared.activationAllowed }
            },
            isTorEnabled: {
                NetworkActivationService.persistedTorPreference()
            },
            awaitTorReady: {
                await TorManager.shared.awaitReady()
            },
            performRequest: { request in
                do {
                    return try await BoundedHTTPDataReader.fetchResponse(
                        request: request,
                        using: TorURLSession.shared,
                        context: .cashu,
                        maximumBytes: CashuMintClient.maxResponseBytes
                    )
                } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
                    throw CashuMintError.responseTooLarge
                } catch let error as URLError where error.code == .badServerResponse {
                    throw CashuMintError.invalidResponse
                }
            }
        )
    }

    static let shared = CashuMintClient()
    static let maxResponseBytes = 256 * 1024

    private let dependencies: Dependencies
    private let panicGeneration = Mutex<UInt64>(0)

    init(dependencies: Dependencies = .live) {
        self.dependencies = dependencies
    }

    /// Invalidates any in-flight mint request that entered `send` before a
    /// panic wipe so it cannot proceed to `performRequest` if Tor later
    /// becomes ready (including under a temporary post-panic Tor lease).
    func resetForPanic() {
        panicGeneration.withLock { $0 &+= 1 }
    }

    private func currentPanicGeneration() -> UInt64 {
        panicGeneration.withLock { $0 }
    }

    static func validatedMintBaseURL(_ raw: String, allowOnion: Bool) -> URL? {
        guard raw.count <= 1024 else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 1024,
              let rawComponents = URLComponents(string: trimmed),
              rawComponents.user == nil,
              rawComponents.password == nil,
              rawComponents.query == nil,
              rawComponents.fragment == nil else {
            return nil
        }
        let canonical = CashuProtocol.canonicalMintURL(trimmed)
        guard !canonical.isEmpty,
              canonical.count <= 1024,
              let url = URL(string: canonical),
              url.user == nil,
              url.password == nil,
              url.query == nil,
              url.fragment == nil,
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        if host == "onion" || host.hasSuffix(".onion") {
            guard allowOnion,
                  (scheme == "http" || scheme == "https"),
                  isValidOnionHost(host) else {
                return nil
            }
            return url
        }
        return NostrProtocol.validatedRemoteHTTPSURL(canonical)
    }

    private static func isValidOnionHost(_ rawHost: String) -> Bool {
        let lower = rawHost.lowercased()
        guard lower.hasSuffix(".onion"), lower != ".onion", !lower.contains("%") else {
            return false
        }
        let prefix = lower.dropLast(".onion".count)
        guard !prefix.isEmpty else { return false }
        let labels = prefix.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return false }
        for label in labels {
            guard !label.isEmpty,
                  label.count <= 63,
                  label.first != "-",
                  label.last != "-" else {
                return false
            }
            let validChars = label.unicodeScalars.allSatisfy { scalar in
                (scalar.value >= 0x61 && scalar.value <= 0x7A)
                    || (scalar.value >= 0x30 && scalar.value <= 0x39)
                    || scalar.value == 0x2D
            }
            guard validChars else { return false }
        }
        return true
    }

    func fetchKeysets(mintURL: String) async throws -> [CashuKeysetInfo] {
        let data = try await send(mintURL: mintURL, path: "/v1/keysets", method: "GET", body: nil)
        struct Response: Decodable {
            let keysets: [CashuKeysetInfo]
        }
        guard let decoded = try? JSONDecoder().decode(Response.self, from: data) else {
            throw CashuMintError.invalidResponse
        }
        return decoded.keysets
    }

    /// Computes the Cashu NUT-02 v1 keyset ID (`"00"` + first 7 bytes of SHA-256 over
    /// the concatenation of 33-byte compressed public keys sorted ascending by numeric amount).
    /// The amount type is generic because the ID covers every key of the keyset, and a
    /// standard 64-key keyset includes 2^63, which does not fit `Int`.
    nonisolated static func deriveNUT02V1KeysetID<Amount: BinaryInteger>(from keys: [Amount: String]) -> String? {
        guard !keys.isEmpty else { return nil }
        let sorted = keys.sorted { $0.key < $1.key }
        var preimage = Data()
        preimage.reserveCapacity(sorted.count * 33)
        for (amount, pubHex) in sorted {
            guard amount > 0,
                  let pubData = Data(hexString: pubHex),
                  pubData.count == 33,
                  BitSecp256k1.isValidCompressedPublicKey(pubData) else {
                return nil
            }
            preimage.append(pubData)
        }
        let digest = Data(SHA256.hash(data: preimage))
        var idBytes = Data([0x00])
        idBytes.append(contentsOf: digest.prefix(7))
        return idBytes.hexEncodedString()
    }

    /// Computes the Cashu NUT-02 v2 keyset ID (`"01"` + 32-byte SHA-256 over
    /// `"amount:pubkey_hex,..."` + `"|unit:<unit>"` [+ `"|input_fee_ppk:<fee>"`] [+ `"|final_expiry:<exp>"`]).
    nonisolated static func deriveNUT02V2KeysetID<Amount: BinaryInteger>(
        from keys: [Amount: String],
        unit: String,
        inputFeePPK: Int?,
        finalExpiry: Int?
    ) -> String? {
        guard !keys.isEmpty, !unit.isEmpty else { return nil }
        let sorted = keys.sorted { $0.key < $1.key }
        var pairs: [String] = []
        pairs.reserveCapacity(sorted.count)
        for (amount, pubHex) in sorted {
            guard amount > 0,
                  let pubData = Data(hexString: pubHex),
                  pubData.count == 33,
                  BitSecp256k1.isValidCompressedPublicKey(pubData) else {
                return nil
            }
            pairs.append("\(amount):\(pubHex.lowercased())")
        }
        var preimage = pairs.joined(separator: ",")
        preimage += "|unit:\(unit.lowercased())"
        if let inputFeePPK, inputFeePPK > 0 {
            preimage += "|input_fee_ppk:\(inputFeePPK)"
        }
        if let finalExpiry {
            preimage += "|final_expiry:\(finalExpiry)"
        }
        let digest = Data(SHA256.hash(data: Data(preimage.utf8)))
        var idBytes = Data([0x01])
        idBytes.append(digest)
        return idBytes.hexEncodedString()
    }

    func fetchKeys(mintURL: String, keysetID: String) async throws -> [Int: String] {
        try await fetchKeysetKeys(mintURL: mintURL, keysetID: keysetID).keys
    }

    func fetchKeysetKeys(mintURL: String, keysetID: String) async throws -> CashuFetchedKeyset {
        let trimmedID = keysetID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty,
              trimmedID.count <= 128,
              trimmedID.allSatisfy(\.isHexDigit) else {
            throw CashuMintError.invalidResponse
        }
        let normalizedID = trimmedID.lowercased()
        let data = try await send(mintURL: mintURL, path: "/v1/keys/\(normalizedID)", method: "GET", body: nil)
        struct KeysetEntry: Decodable {
            let id: String
            let unit: String?
            let inputFeePPK: Int?
            let finalExpiry: Int?
            let keys: [String: String]

            enum CodingKeys: String, CodingKey {
                case id, unit, keys
                case inputFeePPK = "input_fee_ppk"
                case finalExpiry = "final_expiry"
            }
        }
        struct Response: Decodable {
            let keysets: [KeysetEntry]
        }
        guard let decoded = try? JSONDecoder().decode(Response.self, from: data),
              let entry = decoded.keysets.first(where: { $0.id.lowercased() == normalizedID }) else {
            throw CashuMintError.invalidResponse
        }
        var result: [Int: String] = [:]
        // Every valid key the mint returned. The keyset ID commits to all of them, so the
        // check below must hash this set, not `result`: a standard 64-key keyset includes
        // 2^63, which does not fit `Int` and so can never be a proof amount here.
        var committedKeys: [UInt64: String] = [:]
        for (amountStr, pubHex) in entry.keys {
            if let amount = UInt64(amountStr),
               amount > 0,
               let pubData = Data(hexString: pubHex),
               pubData.count == 33,
               BitSecp256k1.isValidCompressedPublicKey(pubData) {
                let normalizedPub = pubHex.lowercased()
                committedKeys[amount] = normalizedPub
                if let usableAmount = Int(exactly: amount) {
                    result[usableAmount] = normalizedPub
                }
            }
        }
        guard !result.isEmpty else {
            throw CashuMintError.invalidResponse
        }
        // NUT-02 keyset ID commitment verification: bind returned denomination pubkeys
        // cryptographically to `keysetID` so a malicious mint cannot serve unique
        // user-tagging pubkeys under a shared keyset ID.
        let normalizedUnit: String?
        let verifiedV2: CashuVerifiedV2Keyset?
        if normalizedID.hasPrefix("00") {
            guard normalizedID.count == 16,
                  Self.deriveNUT02V1KeysetID(from: committedKeys) == normalizedID else {
                throw CashuMintError.invalidResponse
            }
            normalizedUnit = entry.unit?.trimmedOrNilIfEmpty?.lowercased()
            verifiedV2 = nil
        } else if normalizedID.hasPrefix("01") {
            let fee = entry.inputFeePPK ?? 0
            if let explicitFee = entry.inputFeePPK, explicitFee > CashuKeysetInfo.maxInputFeePPK {
                throw CashuMintError.invalidResponse
            }
            guard normalizedID.count == 66,
                  let unit = entry.unit?.trimmedOrNilIfEmpty,
                  Self.deriveNUT02V2KeysetID(
                      from: committedKeys,
                      unit: unit,
                      inputFeePPK: entry.inputFeePPK,
                      finalExpiry: entry.finalExpiry
                  ) == normalizedID else {
                throw CashuMintError.invalidResponse
            }
            normalizedUnit = unit.lowercased()
            // Keep existing full-coverage decoding. Only a complete response can authorize a subset.
            let complete = fee >= 0 && committedKeys.count == entry.keys.count
            verifiedV2 = complete
                ? CashuVerifiedV2Keyset(id: normalizedID, unit: unit.lowercased(), inputFeePPK: fee)
                : nil
        } else {
            throw CashuMintError.invalidResponse
        }
        return CashuFetchedKeyset(keys: result, unit: normalizedUnit, verifiedV2: verifiedV2)
    }

    /// Encodes a NUT-03 `/v1/swap` request body, stripping NUT-12 `dleq` fields
    /// (especially blinding factor `r`) from inputs so the mint cannot link redemption
    /// back to issuance.
    static func encodeSwapRequestBody(
        inputs: [CashuProof],
        outputs: [CashuBlindedMessage]
    ) throws -> Data {
        struct SwapInput: Encodable {
            let id: String
            let amount: Int
            let secret: String
            let C: String
        }
        struct SwapRequest: Encodable {
            let inputs: [SwapInput]
            let outputs: [CashuBlindedMessage]
        }
        let sanitizedInputs = inputs.map {
            SwapInput(id: $0.id, amount: $0.amount, secret: $0.secret, C: $0.C)
        }
        return try JSONEncoder().encode(SwapRequest(inputs: sanitizedInputs, outputs: outputs))
    }

    func swap(
        mintURL: String,
        inputs: [CashuProof],
        outputs: [CashuBlindedMessage]
    ) async throws -> [CashuBlindSignature] {
        struct SwapResponse: Decodable {
            let signatures: [CashuBlindSignature]
        }
        let body = try Self.encodeSwapRequestBody(inputs: inputs, outputs: outputs)
        let data = try await send(mintURL: mintURL, path: "/v1/swap", method: "POST", body: body)
        guard let decoded = try? JSONDecoder().decode(SwapResponse.self, from: data),
              decoded.signatures.count == outputs.count else {
            throw CashuMintError.invalidResponse
        }
        return decoded.signatures
    }

    /// Collapses duplicate proof states for the same normalized `Y` fail-closed:
    /// identical states stay as-is, while any conflicting pair collapses to `.pending`
    /// so callers keep recovery, claim, and send locks intact until the mint is consistent.
    static func mergeCheckState(_ lhs: CashuProofState, _ rhs: CashuProofState) -> CashuProofState {
        lhs == rhs ? lhs : .pending
    }

    /// Normalizes `(Y, state)` entries by lowercasing `Y`, skipping empty keys, and
    /// folding duplicate keys with `mergeCheckState`.
    static func normalizeCheckStates<S: Sequence>(
        _ entries: S
    ) -> [String: CashuProofState] where S.Element == (String, CashuProofState) {
        normalizeCheckStatesWithConflicts(entries).states
    }

    static func normalizeCheckStates(_ rawStates: [String: CashuProofState]) -> [String: CashuProofState] {
        normalizeCheckStates(rawStates.map { ($0.key, $0.value) })
    }

    private static func normalizeCheckStatesWithConflicts<S: Sequence>(
        _ entries: S
    ) -> (states: [String: CashuProofState], conflictCount: Int) where S.Element == (String, CashuProofState) {
        var result: [String: CashuProofState] = [:]
        var conflictedKeys = Set<String>()
        for (rawY, state) in entries {
            let key = rawY.lowercased()
            guard !key.isEmpty else { continue }
            if let existing = result[key] {
                if existing != state {
                    conflictedKeys.insert(key)
                }
                result[key] = mergeCheckState(existing, state)
            } else {
                result[key] = state
            }
        }
        return (result, conflictedKeys.count)
    }

    func checkStates(mintURL: String, ys: [String]) async throws -> [String: CashuProofState] {
        struct CheckRequest: Encodable {
            let Ys: [String]
        }
        struct StateEntry: Decodable {
            let Y: String
            let state: CashuProofState
        }
        struct CheckResponse: Decodable {
            let states: [StateEntry]
        }
        let body = try JSONEncoder().encode(CheckRequest(Ys: ys))
        let data = try await send(mintURL: mintURL, path: "/v1/checkstate", method: "POST", body: body)
        guard let decoded = try? JSONDecoder().decode(CheckResponse.self, from: data) else {
            throw CashuMintError.invalidResponse
        }
        // A row counts only when its `Y` is one of the requested proofs (hex case aside).
        // Rows for other proofs, and rows whose `Y` is padded or empty, are ignored, so a
        // malformed row can neither set a proof's state nor create a conflict for it.
        let requested = Set(ys.map { $0.lowercased() })
        let answered = decoded.states.filter { requested.contains($0.Y.lowercased()) }
        let ignoredCount = decoded.states.count - answered.count
        let normalized = Self.normalizeCheckStatesWithConflicts(answered.map { ($0.Y, $0.state) })
        if normalized.conflictCount > 0 || ignoredCount > 0 {
            SecureLogger.warning(
                "CashuMintClient: /v1/checkstate had \(normalized.conflictCount) proof(s) with conflicting rows (collapsed to pending) and \(ignoredCount) row(s) for proofs not requested (ignored)",
                category: .session
            )
        }
        return normalized.states
    }

    /// NUT-09 (`POST /v1/restore`): recovers blinded signatures for previously submitted
    /// swap outputs after a lost response or mid-swap crash.
    func restore(
        mintURL: String,
        outputs: [CashuBlindedMessage]
    ) async throws -> [(CashuBlindedMessage, CashuBlindSignature)] {
        struct RestoreRequest: Encodable {
            let outputs: [CashuBlindedMessage]
        }
        struct RestoreResponse: Decodable {
            let outputs: [CashuBlindedMessage]
            let signatures: [CashuBlindSignature]
        }
        let body = try JSONEncoder().encode(RestoreRequest(outputs: outputs))
        let data = try await send(mintURL: mintURL, path: "/v1/restore", method: "POST", body: body)
        guard let decoded = try? JSONDecoder().decode(RestoreResponse.self, from: data),
              decoded.outputs.count == decoded.signatures.count else {
            throw CashuMintError.invalidResponse
        }
        return Array(zip(decoded.outputs, decoded.signatures))
    }

    // MARK: - Private HTTP Pipeline

    private func send(mintURL: String, path: String, method: String, body: Data?) async throws -> Data {
        let generation = currentPanicGeneration()
        guard await dependencies.isNetworkActivationAllowed() else {
            throw CashuMintError.networkDisabled
        }
        guard currentPanicGeneration() == generation else {
            throw CashuMintError.networkDisabled
        }
        let torEnabled = dependencies.isTorEnabled()
        if torEnabled {
            let ready = await dependencies.awaitTorReady()
            guard ready else { throw CashuMintError.torUnavailable }
            // Re-check activation and panic generation after Tor readiness so
            // a panic wipe or temporary post-panic Tor lease cannot wake a
            // pre-wipe mint request while normal network activation is closed.
            let allowedAfterWait = await dependencies.isNetworkActivationAllowed()
            guard allowedAfterWait, currentPanicGeneration() == generation else {
                throw CashuMintError.networkDisabled
            }
        }
        guard let baseURL = Self.validatedMintBaseURL(mintURL, allowOnion: torEnabled) else {
            throw CashuMintError.invalidMintURL
        }
        let trimmedBase = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: trimmedBase + path) else {
            throw CashuMintError.invalidMintURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 25
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await dependencies.performRequest(request)

        guard (200..<300).contains(response.statusCode) else {
            // Only classify definitive client-rejection status codes (400 Bad Request,
            // 422 Unprocessable Entity) with a JSON `detail` as `.mintRejected`.
            // Transient proxy/Tor-exit 4xx responses (403 WAF, 404, 408 timeout,
            // 429 rate-limit, 451 geo-block) and 5xx failures often include a JSON
            // `detail` field too and MUST preserve their HTTP status so valid pending
            // proofs are never quarantined and NUT-09 recovery intents stay intact.
            if (response.statusCode == 400 || response.statusCode == 422),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let detail = dict["detail"] as? String, !detail.isEmpty {
                throw CashuMintError.mintRejected(detail)
            }
            throw CashuMintError.httpError(response.statusCode)
        }
        return data
    }
}
