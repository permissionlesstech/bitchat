//
// CashuEnvelope.swift
// bitchat
//
// NUT-XX payment envelope: the NUT-18 payload encrypted with NIP-44 v2 to the
// receiver's single-use request key. See docs/cashu-attestation.md.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitNostrCore
import BitSecp256k1
import Foundation
import Security

enum CashuEnvelope {
    enum Failure: Error { case malformed }

    static func randomBytes(_ count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else { throw Failure.malformed }
        return Data(bytes)
    }

    /// Compressed secp256k1 public key of a 32-byte secret.
    static func publicKey(_ secret: Data) throws -> Data {
        try BitSecp256k1.publicKeyFromPrivateKey(secret)
    }

    /// NIP-44 conversation key of a private key and a compressed public key (its x coordinate is what counts).
    static func conversationKey(secret: Data, publicKey: Data) throws -> Data {
        guard publicKey.count == 33, BitSecp256k1.isValidCompressedPublicKey(publicKey) else { throw Failure.malformed }
        return try NIP44v2.conversationKey(privateKey: secret, peerXOnlyPublicKey: Data(publicKey.dropFirst()))
    }

    /// Returns the payer's ephemeral public key `E` (hex) and the NIP-44 payload `c`.
    static func seal(_ plaintext: Data, to k: Data, ephemeral: Data? = nil, nonce: Data? = nil) throws -> (E: String, c: String) {
        let secret = try ephemeral ?? randomBytes(32)
        guard let text = String(data: plaintext, encoding: .utf8) else { throw Failure.malformed }
        let c = try NIP44v2.encrypt(plaintext: text, conversationKey: try conversationKey(secret: secret, publicKey: k), nonce: nonce)
        return (try publicKey(secret).hexEncodedString(), c)
    }

    static func open(_ c: String, from E: Data, secret: Data) throws -> Data {
        Data(try NIP44v2.decrypt(payload: c, conversationKey: try conversationKey(secret: secret, publicKey: E)).utf8)
    }
}

/// NUT-18 payment payload, plus NUT-XX evidence when the payer attests.
struct CashuPayload: Codable, Equatable {
    var id: String?
    var mint: String
    var unit = "sat"
    var proofs: [CashuProof]
    var att: CashuEvidence?

    init(id: String?, mint: String, proofs: [CashuProof], att: CashuEvidence? = nil) {
        (self.id, self.mint, self.proofs, self.att) = (id, mint, proofs, att)
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(String.self, forKey: .id)
        mint = try values.decode(String.self, forKey: .mint)
        unit = try values.decode(String.self, forKey: .unit)
        proofs = try values.decode([CashuProof].self, forKey: .proofs)
        // Evidence this build cannot read (a later format) must not cost the payer the ecash.
        att = try? values.decodeIfPresent(CashuEvidence.self, forKey: .att)
    }
}
