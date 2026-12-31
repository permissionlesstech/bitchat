import BitNostrCore
import BitSecp256k1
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
        NostrEventCrypto.isWithinInboundTagLimits(
            tags,
            maxTags: TransportConfig.nostrMaxEventTags,
            maxTagValues: TransportConfig.nostrMaxEventTagValues,
            maxTagValueBytes: TransportConfig.nostrMaxEventTagValueBytes
        )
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

    /// Validate that the event ID and Schnorr signature match the content and pubkey.
    /// Returns false when the signature is missing, malformed, non-canonical hex,
    /// or does not verify.
    func isValidSignature() -> Bool {
        guard let sig = sig,
              NostrEventCrypto.isLowercaseHex(id, expectedUTF8Count: 64),
              NostrEventCrypto.isLowercaseHex(pubkey, expectedUTF8Count: 64),
              NostrEventCrypto.isLowercaseHex(sig, expectedUTF8Count: 128),
              let sigData = Data(hexString: sig),
              let pubData = Data(hexString: pubkey),
              sigData.count == 64,
              pubData.count == 32
        else {
            return false
        }

        return NostrEventCrypto.verifyEventSignature(
            idHex: id,
            pubkeyHex: pubkey,
            pubkeyData: pubData,
            createdAt: created_at,
            kind: kind,
            tags: tags,
            content: content,
            signatureData: sigData
        )
    }

    /// Whether the ID and the hex fields have the exact form that we expect.
    /// Relays can accept other forms, so a mismatch does not prove a forgery.
    /// An event that passes here but fails `isValidSignature()` is forged.
    func hasCanonicalIDAndHex() -> Bool {
        guard let sig,
              NostrEventCrypto.isLowercaseHex(sig, expectedUTF8Count: 128),
              NostrEventCrypto.isLowercaseHex(pubkey, expectedUTF8Count: 64) else { return false }
        return calculateEventId().0 == id
    }

    private func calculateEventId() -> (String, Data) {
        let computed = NostrEventCrypto.computeEventID(
            pubkey: pubkey,
            createdAt: created_at,
            kind: kind,
            tags: tags,
            content: content
        )
        return (computed.idHex, computed.digest)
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
