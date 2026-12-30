//
// CashuTokenDecoder.swift
// bitchat
//
// Decodes Cashu ecash tokens (V3 `cashuA` = base64url JSON, V4 `cashuB` =
// base64url CBOR) to summarize them for chat chips and gate pasted `/pay`
// sends: total amount, unit, mint host, and memo. Full cryptographic token
// decoding and mint swaps live in `CashuProtocol` / `CashuWalletStore`.
//
// This parses attacker-controlled message content, so every path is
// bounds-checked, size-capped, and returns nil instead of trapping.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CoreFoundation
import Foundation
import Synchronization

enum CashuTokenDecoder {

    struct TokenInfo: Equatable, Sendable {
        /// Token serialization version: "A" (JSON) or "B" (CBOR).
        let version: String
        /// Sum of all proof amounts; nil when no valid amounts were found.
        let amount: Int?
        /// Currency unit as declared by the token (commonly "sat"), if any.
        let unit: String?
        /// Host of the mint URL (or "<first> +N" for multi-mint V3 tokens), for display.
        let mintHost: String?
        /// Optional sender memo, sanitized for display.
        let memo: String?

        /// "500 sat" style summary, defaulting the unit to sats per NUT-00.
        var displayAmount: String? {
            amount.map { "\($0) \(unit ?? "sat")" }
        }
    }

    /// Upper bound on accepted token length in characters. Supports full 256-proof
    /// V3/V4 tokens with 64-hex secrets and NUT-12 DLEQ metadata while bounding abuse.
    static let maxTokenLength = 160_000
    /// Per-proof and total amount sanity caps (order of total sats in existence).
    private static let maxAmount: Int64 = 2_100_000_000_000_000

    private static let allowedTokenCharacterSet: CharacterSet = CharacterSet.alphanumerics
        .union(CharacterSet(charactersIn: "-_+/=."))

    /// Fast 128-entry ASCII table covering `[A-Za-z0-9-_+/=.]` so valid base64 /
    /// base64url Cashu tokens never allocate or bridge to Foundation `CharacterSet`.
    private static let allowedASCIIBytes: [Bool] = {
        var table = [Bool](repeating: false, count: 128)
        for b in UInt8(ascii: "0")...UInt8(ascii: "9") { table[Int(b)] = true }
        for b in UInt8(ascii: "A")...UInt8(ascii: "Z") { table[Int(b)] = true }
        for b in UInt8(ascii: "a")...UInt8(ascii: "z") { table[Int(b)] = true }
        for ch in ["-", "_", "+", "/", "=", "."] {
            if let b = ch.utf8.first { table[Int(b)] = true }
        }
        return table
    }()

    // MARK: - Public API

    /// Extracts the bare `cashuA…`/`cashuB…` token from raw text that may be
    /// a `cashu:`/`cashu://` URI and/or percent-encoded. Returns nil when the
    /// input doesn't look like a Cashu token at all.
    static func bareToken(from raw: String) -> String? {
        var token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = token.lowercased()
        if lower.hasPrefix("cashu://") {
            token = String(token.dropFirst(8))
        } else if lower.hasPrefix("cashu:") {
            token = String(token.dropFirst(6))
        }
        if token.contains("%"), let decoded = token.removingPercentEncoding {
            token = decoded
        }
        guard token.count >= 12, token.count <= maxTokenLength else { return nil }
        guard token.hasPrefix("cashuA") || token.hasPrefix("cashuB") else { return nil }
        // Base64 / base64url payload charset ('.' appears in some legacy multi-part tokens)
        var allASCIIAllowed = true
        for b in token.utf8 {
            if b >= 128 {
                allASCIIAllowed = false
                break
            }
            if !allowedASCIIBytes[Int(b)] {
                return nil
            }
        }
        if !allASCIIAllowed {
            guard token.unicodeScalars.allSatisfy({ allowedTokenCharacterSet.contains($0) }) else { return nil }
        }
        return token
    }

    private final class DecodeCacheEntry: NSObject, @unchecked Sendable {
        let info: TokenInfo?
        init(_ info: TokenInfo?) { self.info = info }
    }

    private final class PermissiveDecodeCache: Sendable {
        private struct State {
            var generation: UInt64 = 0
            let cache: NSCache<NSString, DecodeCacheEntry> = {
                let c = NSCache<NSString, DecodeCacheEntry>()
                c.countLimit = 256
                c.totalCostLimit = 1_024 * 1_024
                return c
            }()
        }

        private let state = Mutex(State())

        func lookup(for key: String) -> (entry: DecodeCacheEntry?, generation: UInt64) {
            state.withLock { ($0.cache.object(forKey: key as NSString), $0.generation) }
        }

        func store(_ info: TokenInfo?, for key: String, expectedGeneration: UInt64) {
            state.withLock { state in
                guard state.generation == expectedGeneration else { return }
                state.cache.setObject(DecodeCacheEntry(info), forKey: key as NSString, cost: max(1, key.utf8.count))
            }
        }

        func reset() {
            state.withLock { state in
                state.generation &+= 1
                state.cache.removeAllObjects()
            }
        }
    }

    private static let permissiveCache = PermissiveDecodeCache()

    /// Panic-wipe hook: evicts cached bearer ecash token strings and decoded
    /// mint/memo metadata from process memory, and fences any in-flight decode.
    static func resetForPanic() {
        permissiveCache.reset()
    }

    #if DEBUG
    static func hasCachedDecode(for raw: String) -> Bool {
        permissiveCache.lookup(for: raw).entry != nil
    }
    #endif

    /// Returns a best-effort display summary for a raw token or Cashu URI.
    /// A V4 payload the reader cannot parse can still produce a generic chip.
    /// Strict mode is for pasted-token `/pay`. It requires a positive total and
    /// a valid amount in every proof of every group, without a generic fallback.
    static func decode(_ raw: String, strict: Bool = false) -> TokenInfo? {
        guard !strict, raw.utf8.count <= maxTokenLength else {
            return decodeUncached(raw, strict: strict)
        }
        let (cached, generation) = permissiveCache.lookup(for: raw)
        if let cached {
            return cached.info
        }
        let decoded = decodeUncached(raw, strict: false)
        permissiveCache.store(decoded, for: raw, expectedGeneration: generation)
        return decoded
    }

    private static func decodeUncached(_ raw: String, strict: Bool) -> TokenInfo? {
        guard let token = bareToken(from: raw) else { return nil }
        let version = String(token[token.index(token.startIndex, offsetBy: 5)])
        guard let payload = decodeBase64URL(String(token.dropFirst(6))) else {
            return nil
        }
        let info: TokenInfo?
        switch version {
        case "A":
            info = decodeV3(payload, strict: strict)
        case "B":
            if let walked = decodeV4(payload, strict: strict) {
                info = walked
            } else if strict {
                // Couldn't cleanly walk the CBOR — refuse to send it.
                return nil
            } else {
                info = TokenInfo(version: "B", amount: nil, unit: nil, mintHost: nil, memo: nil)
            }
        default:
            return nil
        }
        guard let info else { return nil }
        if strict {
            // A sendable token must resolve to a positive, sane amount.
            guard let amount = info.amount, amount > 0 else { return nil }
        }
        return info
    }

    // MARK: - Base64url

    /// Decodes an unpadded or canonically padded (RFC 4648) base64/base64url token payload,
    /// rejecting empty payloads, embedded `=`, incomplete padding, and excess trailing `=`.
    static func decodeBase64URL(_ input: String) -> Data? {
        let utf8 = input.utf8
        var trailingPadding = 0
        for byte in utf8.reversed() {
            if byte == UInt8(ascii: "=") {
                trailingPadding += 1
            } else {
                break
            }
        }
        if trailingPadding > 0 {
            guard trailingPadding <= 2, utf8.count % 4 == 0 else { return nil }
        }
        guard let endIndex = utf8.index(
            utf8.endIndex,
            offsetBy: -trailingPadding,
            limitedBy: utf8.startIndex
        ), endIndex > utf8.startIndex else {
            return nil
        }
        let unpadded = String(input[..<endIndex])
        guard let data = Base64URLCoding.decode(unpadded), !data.isEmpty else {
            return nil
        }
        return data
    }

    // MARK: - V3 (JSON)

    /// Extracts a positive integer-typed JSON number, rejecting JSON booleans,
    /// floating-point or exponent spellings (which Foundation may have rounded
    /// before reaching `NSNumber`), and values outside `Int64`.
    static func parseJSONIntegerAmount(_ raw: Any?) -> Int64? {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(number),
              let value = Int64(exactly: number),
              value > 0 else {
            return nil
        }
        return value
    }

    private static func decodeV3(_ payload: Data, strict: Bool) -> TokenInfo? {
        guard let obj = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let entries = obj["token"] as? [[String: Any]],
              !entries.isEmpty else {
            return nil
        }
        var total: Int64 = 0
        var sawAmount = false
        var hasMalformedProof = false
        var firstHost: String?
        var seenHosts = Set<String>()
        var hasUnresolvedMintHost = false
        var seenSecretsByMint: [String: Set<Data>] = [:]
        for entry in entries {
            let canonicalMint: String
            if let mint = entry["mint"] as? String {
                canonicalMint = CashuProtocol.canonicalMintURL(mint)
                if let host = normalizedHost(from: mint) {
                    if firstHost == nil {
                        firstHost = String(host.prefix(48))
                    }
                    seenHosts.insert(host)
                } else {
                    hasUnresolvedMintHost = true
                }
            } else {
                canonicalMint = ""
                hasUnresolvedMintHost = true
            }
            guard let proofs = entry["proofs"] as? [[String: Any]], !proofs.isEmpty else {
                if strict { return nil }
                hasMalformedProof = true
                continue
            }
            var entrySecrets = seenSecretsByMint.removeValue(forKey: canonicalMint) ?? []
            for proof in proofs {
                guard let value = parseJSONIntegerAmount(proof["amount"]),
                      value <= maxAmount else {
                    if strict { return nil }
                    hasMalformedProof = true
                    continue
                }
                if let secret = proof["secret"] as? String, !secret.isEmpty {
                    // Cashu hashes UTF-8 secret bytes (`secretPointY`), independent of Swift's
                    // Unicode canonical equality.
                    if !entrySecrets.insert(Data(secret.utf8)).inserted {
                        if strict { return nil }
                        hasMalformedProof = true
                        continue
                    }
                }
                total += value
                guard total <= maxAmount else { return nil }
                sawAmount = true
            }
            if !entrySecrets.isEmpty {
                seenSecretsByMint[canonicalMint] = entrySecrets
            }
        }
        let parsedUnit = parseJSONUnit(obj["unit"])
        if strict, parsedUnit.isInvalid { return nil }
        let mintHost: String?
        if let firstHost, !(entries.count > 1 && hasUnresolvedMintHost) {
            mintHost = seenHosts.count > 1 ? "\(firstHost) +\(seenHosts.count - 1)" : firstHost
        } else {
            mintHost = nil
        }
        return TokenInfo(
            version: "A",
            amount: (sawAmount && !hasMalformedProof && !parsedUnit.isInvalid) ? Int(total) : nil,
            unit: parsedUnit.value,
            mintHost: mintHost,
            memo: sanitizedMemo(obj["memo"] as? String)
        )
    }

    // MARK: - V4 (CBOR)

    /// Minimal walk of the NUT-00 TokenV4 CBOR map:
    /// { "m": mint, "u": unit, "d": memo, "t": [ { "i": bytes, "p": [ { "a": amount, … } ] } ] }
    private static func decodeV4(_ payload: Data, strict: Bool) -> TokenInfo? {
        var reader = CashuCBORReader(data: payload, mode: .chat)
        guard case .map(let pairs)? = reader.readCompleteValue() else { return nil }
        var mintHost: String?
        var parsedUnit: ParsedUnit = .omitted
        var memo: String?
        var total: Int64 = 0
        var sawAmount = false
        var hasMalformedProof = false
        var seenSecrets = Set<ArraySlice<UInt8>>()
        for (key, value) in pairs {
            guard case .text(let name, _) = key else { continue }
            switch (name, value) {
            case ("m", .text(let mint, _)):
                mintHost = sanitizedHost(from: mint)
            case ("u", .text(let u, _)):
                parsedUnit = parseUnitText(u)
            case ("u", _):
                parsedUnit = .invalid
            case ("d", .text(let d, _)):
                memo = sanitizedMemo(d)
            case ("t", .array(let groups)):
                for groupValue in groups {
                    guard case .map(let group) = groupValue,
                          case .array(let proofs)? = cborValue("p", in: group), !proofs.isEmpty else {
                        if strict { return nil }
                        hasMalformedProof = true
                        continue
                    }
                    for proofValue in proofs {
                        guard case .map(let proof) = proofValue,
                              case .uint(let amount)? = cborValue("a", in: proof),
                              amount > 0, amount <= UInt64(maxAmount) else {
                            if strict { return nil }
                            hasMalformedProof = true
                            continue
                        }
                        if case .text(_, let secretUTF8)? = cborValue("s", in: proof), !secretUTF8.isEmpty {
                            // Compare raw UTF-8 secret bytes to match `CashuProtocol.secretPointY`.
                            if !seenSecrets.insert(secretUTF8).inserted {
                                if strict { return nil }
                                hasMalformedProof = true
                                continue
                            }
                        }
                        total += Int64(amount)
                        guard total <= maxAmount else { return nil }
                        sawAmount = true
                    }
                }
            default:
                break
            }
        }
        if strict, parsedUnit.isInvalid { return nil }
        return TokenInfo(
            version: "B",
            amount: (sawAmount && !hasMalformedProof && !parsedUnit.isInvalid) ? Int(total) : nil,
            unit: parsedUnit.value,
            mintHost: mintHost,
            memo: memo
        )
    }

    private static func cborValue(_ name: String, in pairs: [(CashuCBORReader.Value, CashuCBORReader.Value)]) -> CashuCBORReader.Value? {
        pairs.first { key, _ in
            if case .text(let candidate, _) = key { return candidate == name }
            return false
        }?.1
    }

    // MARK: - Display Sanitization (values are attacker-controlled)

    private enum ParsedUnit {
        case omitted
        case valid(String)
        case invalid

        var value: String? {
            if case .valid(let unit) = self { return unit }
            return nil
        }

        var isInvalid: Bool {
            if case .invalid = self { return true }
            return false
        }
    }

    private static func parseJSONUnit(_ raw: Any?) -> ParsedUnit {
        guard let raw, !(raw is NSNull) else { return .omitted }
        guard let string = raw as? String else { return .invalid }
        return parseUnitText(string)
    }

    private static func parseUnitText(_ raw: String) -> ParsedUnit {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .omitted }
        guard trimmed.count <= 12,
              trimmed.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else {
            return .invalid
        }
        return .valid(trimmed)
    }

    private static func normalizedHost(from mint: String) -> String? {
        let trimmed = mint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 512,
              let host = URL(string: CashuProtocol.canonicalMintURL(trimmed))?.host,
              !host.isEmpty else {
            return nil
        }
        return host.lowercased()
    }

    private static func sanitizedHost(from mint: String) -> String? {
        normalizedHost(from: mint).map { String($0.prefix(48)) }
    }

    private static func sanitizedMemo(_ memo: String?) -> String? {
        guard let memo, memo.count <= 512 else { return nil }
        let stripped = CharacterSet.controlCharacters.union(.newlines)
        var cleaned = ""
        cleaned.unicodeScalars.append(contentsOf: memo.unicodeScalars.filter { !stripped.contains($0) })
        cleaned = cleaned.trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(80))
    }
}
