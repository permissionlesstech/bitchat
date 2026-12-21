import BitSecp256k1
import CommonCrypto
import Foundation
import Security

/// Nostr Event structure
struct NostrEvent: Codable, Sendable {
    var id: String
    let pubkey: String
    let created_at: Int
    let kind: Int
    let tags: [[String]]
    let content: String
    var sig: String?
    
    init(
        pubkey: String,
        createdAt: Date,
        kind: NostrProtocol.EventKind,
        tags: [[String]],
        content: String
    ) {
        self.pubkey = pubkey
        self.created_at = Int(createdAt.timeIntervalSince1970)
        self.kind = kind.rawValue
        self.tags = tags
        self.content = content
        self.sig = nil
        self.id = "" // Will be set during signing
    }
    
    init(from dict: [String: Any]) throws {
        guard let pubkey = dict["pubkey"] as? String,
              let createdAt = dict["created_at"] as? Int,
              let kind = dict["kind"] as? Int,
              let tags = dict["tags"] as? [[String]],
              let content = dict["content"] as? String else {
            throw NostrError.invalidEvent
        }

        guard Self.isWithinInboundTagLimits(tags) else {
            throw NostrError.invalidEvent
        }
        
        self.id = dict["id"] as? String ?? ""
        self.pubkey = pubkey
        self.created_at = createdAt
        self.kind = kind
        self.tags = tags
        self.content = content
        self.sig = dict["sig"] as? String
    }

    /// Bounds untrusted relay tag arrays so attackers cannot force large
    /// allocations or expensive joins on the inbound hot path.
    static func isWithinInboundTagLimits(_ tags: [[String]]) -> Bool {
        guard tags.count <= TransportConfig.nostrMaxEventTags else { return false }

        for tag in tags {
            guard tag.count <= TransportConfig.nostrMaxEventTagValues else { return false }
            guard tag.allSatisfy({ $0.utf8.count <= TransportConfig.nostrMaxEventTagValueBytes }) else {
                return false
            }
        }

        return true
    }
    
    /// Returns a copy with its NIP-01 `id` computed and `sig` cleared (used for unsigned NIP-17 rumors).
    func withComputedEventId() throws -> NostrEvent {
        let (eventId, _) = calculateEventId()
        var copy = self
        copy.id = eventId
        copy.sig = nil
        return copy
    }

    func sign(with key: BitSecp256k1.SchnorrPrivateKey) throws -> NostrEvent {
        let (eventId, eventIdHash) = calculateEventId()

        // Sign with Schnorr (BIP-340)
        let messageBytes = [UInt8](eventIdHash)
        var auxRand = [UInt8](repeating: 0, count: 32)
        let auxStatus = auxRand.withUnsafeMutableBytes { ptr in
            SecRandomCopyBytes(kSecRandomDefault, 32, ptr.baseAddress!)
        }
        guard auxStatus == errSecSuccess else {
            throw NostrError.cryptographicFailure
        }
        let schnorrSignature = try key.sign(message: messageBytes, auxiliaryRand: auxRand)

        let signatureHex = schnorrSignature.hexEncodedString()

        var signed = self
        signed.id = eventId
        signed.sig = signatureHex
        return signed
    }

    /// Returns true iff every byte is lowercase ASCII hex (`0-9`, `a-f`).
    /// Enforcing NIP-01 lowercase hex prevents case-variant replay bypasses
    /// against case-sensitive event-ID deduplication caches.
    @inline(__always)
    private static func isLowercaseHex(_ value: String) -> Bool {
        for byte in value.utf8 {
            let isDigit = byte >= 0x30 && byte <= 0x39
            let isLowerAlpha = byte >= 0x61 && byte <= 0x66
            if !isDigit && !isLowerAlpha {
                return false
            }
        }
        return true
    }

    /// Validate that the event ID and Schnorr signature match the content and pubkey.
    /// Returns false when the signature is missing, malformed, non-canonical hex,
    /// or does not verify.
    func isValidSignature() -> Bool {
        guard let sig = sig,
              sig.utf8.count == 128,
              pubkey.utf8.count == 64,
              id.utf8.count == 64,
              Self.isLowercaseHex(id),
              Self.isLowercaseHex(pubkey),
              Self.isLowercaseHex(sig),
              let sigData = Data(hexString: sig),
              let pubData = Data(hexString: pubkey),
              let claimedIdBytes = Data(hexString: id),
              sigData.count == 64,
              pubData.count == 32,
              claimedIdBytes.count == 32
        else {
            return false
        }

        // Stream canonical NIP-01 JSON directly into CC_SHA256 without ObjC
        // JSONSerialization bridging or heap allocation, then compare the raw
        // 32-byte digest against `claimedIdBytes`.
        var digest = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
        computeEventIdDigest(into: &digest)

        let idMatches = withUnsafeBytes(of: &digest) { digestRaw -> Bool in
            claimedIdBytes.withUnsafeBytes { claimedRaw -> Bool in
                guard let a = digestRaw.baseAddress, let b = claimedRaw.baseAddress else { return false }
                return memcmp(a, b, 32) == 0
            }
        }
        guard idMatches else { return false }

        return withUnsafeBytes(of: &digest) { digestRaw in
            BitSecp256k1.verifySchnorr(
                signature: sigData,
                messageBytes: digestRaw,
                xonlyPublicKey: pubData
            )
        }
    }

    /// Whether the ID and the hex fields have the exact form that we expect.
    /// Relays can accept other forms, so a mismatch does not prove a forgery.
    /// An event that passes here but fails `isValidSignature()` is forged.
    func hasCanonicalIDAndHex() -> Bool {
        guard let sig,
              sig.utf8.count == 128,
              pubkey.utf8.count == 64,
              Self.isLowercaseHex(sig),
              Self.isLowercaseHex(pubkey) else { return false }
        return calculateEventId().0 == id
    }

    private func calculateEventId() -> (String, Data) {
        var digest = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
        computeEventIdDigest(into: &digest)
        return withUnsafeBytes(of: &digest) { raw in
            let data = Data(raw)
            return (data.hexEncodedString(), data)
        }
    }

    /// Streams canonical NIP-01 JSON `[0,<pubkey>,<created_at>,<kind>,<tags>,<content>]`
    /// directly into `CC_SHA256_CTX` via a 512-byte stack buffer (zero ObjC bridging,
    /// zero intermediate `Data` allocation). Matches `JSONSerialization` with
    /// `.withoutEscapingSlashes` byte-for-byte.
    private func computeEventIdDigest(into digest: inout (UInt64, UInt64, UInt64, UInt64)) {
        var ctx = CC_SHA256_CTX()
        CC_SHA256_Init(&ctx)

        var scratch = [UInt8](repeating: 0, count: 512)
        var scratchCount = 0

        @inline(__always)
        func flush() {
            if scratchCount > 0 {
                scratch.withUnsafeBufferPointer { buf in
                    _ = CC_SHA256_Update(&ctx, buf.baseAddress, CC_LONG(scratchCount))
                }
                scratchCount = 0
            }
        }

        @inline(__always)
        func emitByte(_ byte: UInt8) {
            if scratchCount == 512 { flush() }
            scratch[scratchCount] = byte
            scratchCount &+= 1
        }

        @inline(__always)
        func emitBytes(_ ptr: UnsafePointer<UInt8>, count: Int) {
            guard count > 0 else { return }
            if count >= 256 {
                flush()
                _ = CC_SHA256_Update(&ctx, ptr, CC_LONG(count))
                return
            }
            if scratchCount &+ count > 512 { flush() }
            scratch.withUnsafeMutableBufferPointer { buf in
                buf.baseAddress!.advanced(by: scratchCount).update(from: ptr, count: count)
            }
            scratchCount &+= count
        }

        @inline(__always)
        func emitInt(_ value: Int) {
            let num = value
            if num == 0 {
                emitByte(UInt8(ascii: "0"))
                return
            }
            var negative = false
            var mag: UInt64
            if num < 0 {
                negative = true
                mag = UInt64(bitPattern: Int64(0) &- Int64(num))
            } else {
                mag = UInt64(num)
            }
            var digits = (
                UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
                UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
                UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
                UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0)
            )
            var len = 0
            withUnsafeMutableBytes(of: &digits) { raw in
                let dst = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                while mag > 0 {
                    dst[len] = UInt8(48 &+ (mag % 10))
                    mag /= 10
                    len &+= 1
                }
                if negative { emitByte(UInt8(ascii: "-")) }
                while len > 0 {
                    len &-= 1
                    emitByte(dst[len])
                }
            }
        }

        @inline(__always)
        func emitJSONString(_ value: String) {
            emitByte(UInt8(ascii: "\""))
            var copy = value
            copy.withUTF8 { utf8 in
                guard let base = utf8.baseAddress else { return }
                let count = utf8.count
                var runStart = 0
                var i = 0
                while i < count {
                    let b = base[i]
                    if b >= 0x20 && b != UInt8(ascii: "\"") && b != UInt8(ascii: "\\") {
                        i &+= 1
                        continue
                    }
                    if i > runStart {
                        emitBytes(base.advanced(by: runStart), count: i &- runStart)
                    }
                    emitByte(UInt8(ascii: "\\"))
                    switch b {
                    case UInt8(ascii: "\""): emitByte(UInt8(ascii: "\""))
                    case UInt8(ascii: "\\"): emitByte(UInt8(ascii: "\\"))
                    case 0x08: emitByte(UInt8(ascii: "b"))
                    case 0x09: emitByte(UInt8(ascii: "t"))
                    case 0x0A: emitByte(UInt8(ascii: "n"))
                    case 0x0C: emitByte(UInt8(ascii: "f"))
                    case 0x0D: emitByte(UInt8(ascii: "r"))
                    default:
                        // \u00XX lowercase hex matching JSONSerialization / NIP-01
                        emitByte(UInt8(ascii: "u"))
                        emitByte(UInt8(ascii: "0"))
                        emitByte(UInt8(ascii: "0"))
                        let hi = b &>> 4
                        let lo = b & 0x0F
                        emitByte(hi < 10 ? hi &+ 48 : hi &+ 87)
                        emitByte(lo < 10 ? lo &+ 48 : lo &+ 87)
                    }
                    i &+= 1
                    runStart = i
                }
                if count > runStart {
                    emitBytes(base.advanced(by: runStart), count: count &- runStart)
                }
            }
            emitByte(UInt8(ascii: "\""))
        }

        // [0,<pubkey>,<created_at>,<kind>,<tags>,<content>]
        emitByte(UInt8(ascii: "["))
        emitByte(UInt8(ascii: "0"))
        emitByte(UInt8(ascii: ","))
        emitJSONString(pubkey)
        emitByte(UInt8(ascii: ","))
        emitInt(created_at)
        emitByte(UInt8(ascii: ","))
        emitInt(kind)
        emitByte(UInt8(ascii: ","))
        emitByte(UInt8(ascii: "["))
        for (ti, tag) in tags.enumerated() {
            if ti > 0 { emitByte(UInt8(ascii: ",")) }
            emitByte(UInt8(ascii: "["))
            for (ei, elem) in tag.enumerated() {
                if ei > 0 { emitByte(UInt8(ascii: ",")) }
                emitJSONString(elem)
            }
            emitByte(UInt8(ascii: "]"))
        }
        emitByte(UInt8(ascii: "]"))
        emitByte(UInt8(ascii: ","))
        emitJSONString(content)
        emitByte(UInt8(ascii: "]"))
        flush()

        withUnsafeMutableBytes(of: &digest) { raw in
            _ = CC_SHA256_Final(raw.baseAddress?.assumingMemoryBound(to: UInt8.self), &ctx)
        }
    }

    func jsonString() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(self)
        return String(data: data, encoding: .utf8) ?? ""
    }
}

enum NostrError: Error {
    case invalidPublicKey
    case invalidEvent
    case invalidCiphertext
    case cryptographicFailure
}
