//
// Data+SHA256.swift
// BitFoundation
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import struct Foundation.Data
private import struct CryptoKit.SHA256

public extension Data {
    /// Returns the hex representation of SHA256 hash
    func sha256Fingerprint() -> String {
        Self.hexString(from: sha256Digest, byteCount: SHA256.byteCount)
    }

    /// Returns the SHA256 hash wrapped in Data
    func sha256Hash() -> Data {
        Data(sha256Digest)
    }

    func sha256Hex() -> String {
        Self.hexString(from: sha256Digest, byteCount: SHA256.byteCount)
    }

    /// Returns the lowercase hex encoding of the first `byteCount` bytes of SHA256(self)
    /// without allocating an intermediate `Data`.
    func sha256PrefixHex(bytes byteCount: Int) -> String {
        let clamped = Swift.max(0, Swift.min(byteCount, SHA256.byteCount))
        guard clamped > 0 else { return "" }
        return Self.hexString(from: sha256Digest, byteCount: clamped)
    }
}

public extension BitchatPacket {
    /// Hex prefix of a SHA-256 over every field a relay leaves as it found
    /// it: version, type, timestamp, sender, recipient, route, signature and
    /// payload. Together they hold everything a signature or a Noise session
    /// authenticates. Duplicate suppression keys on this digest, so a copy
    /// that changes any of those fields is a different packet, and a copy
    /// that changes none of them passes or fails authentication exactly as
    /// the original does.
    ///
    /// `ttl` and `isRSR` are left out: relays change them and nothing signs
    /// them. A signed packet contributes its payload as it arrived on the
    /// wire, because the signature covers the compressed bytes. An unsigned
    /// packet contributes the decoded payload, so two encodings of one
    /// payload stay one packet.
    func relayInvariantDigestHex(bytes byteCount: Int) -> String {
        let clamped = Swift.max(0, Swift.min(byteCount, SHA256.byteCount))
        guard clamped > 0 else { return "" }

        // Fixed-width fields go in as they are. Every optional or
        // variable-length field follows a presence byte and its own length,
        // so two different packets never feed the hash the same bytes.
        var hasher = SHA256()
        func absorbInteger<T: FixedWidthInteger>(_ value: T) {
            var value = value
            Swift.withUnsafeBytes(of: &value) { hasher.update(bufferPointer: $0) }
        }
        func absorbField(_ field: Data?) {
            guard let field else {
                absorbInteger(UInt8(0))
                return
            }
            absorbInteger(UInt8(1))
            absorbInteger(UInt64(field.count))
            hasher.update(data: field)
        }

        absorbInteger(version)
        absorbInteger(type)
        absorbInteger(timestamp)
        absorbField(senderID)
        absorbField(recipientID)
        if let route {
            absorbInteger(UInt8(1))
            absorbInteger(UInt64(route.count))
            route.forEach { absorbField($0) }
        } else {
            absorbInteger(UInt8(0))
        }
        absorbField(signature)
        if signature != nil, case .compressed(let wireBytes)? = wirePayload {
            absorbInteger(UInt8(1))
            absorbField(wireBytes)
        } else {
            absorbInteger(UInt8(0))
            absorbField(payload)
        }
        return Data.hexString(from: hasher.finalize(), byteCount: clamped)
    }
}

internal extension Data {
    /// Returns the first `byteCount` raw bytes of SHA256(self) without hex round-tripping.
    func sha256PrefixBytes(_ byteCount: Int) -> Data {
        let clamped = Swift.max(0, Swift.min(byteCount, SHA256.byteCount))
        guard clamped > 0 else { return Data() }
        return sha256Digest.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return Data() }
            return Data(bytes: base, count: clamped)
        }
    }
}

private extension Data {
    var sha256Digest: SHA256.Digest {
        SHA256.hash(data: self)
    }

    static func hexString(from digest: SHA256.Digest, byteCount: Int) -> String {
        digest.withUnsafeBytes { raw in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return ""
            }
            return Self.hexEncodeBytes(src, count: byteCount)
        }
    }
}
