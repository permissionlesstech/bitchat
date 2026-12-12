//
// X25519TestKEM.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CryptoKit
import Foundation
@testable import bitchat

/// A small KEM built from X25519 so the state machine can be tested on any
/// OS version. It is NOT post-quantum; production uses X-Wing.
struct X25519TestKEM: NoiseHybridKEM {
    var suite: UInt8 = 0x7F
    var publicKeySize: Int { 32 }
    var ciphertextSize: Int { 32 }
    /// When set, decapsulation returns an unrelated secret, simulating a
    /// peer whose key agreement diverged.
    var corruptDecapsulation = false

    func generateKeyPair() throws -> NoiseHybridKEMKeyPair {
        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        let corrupt = corruptDecapsulation
        return NoiseHybridKEMKeyPair(
            publicKey: privateKey.publicKey.rawRepresentation,
            decapsulate: { ciphertext in
                if corrupt { return SymmetricKey(size: .bits256) }
                let ephemeral = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: ciphertext)
                return Self.secret(try privateKey.sharedSecretFromKeyAgreement(with: ephemeral))
            }
        )
    }

    func encapsulate(to publicKey: Data) throws -> (sharedSecret: SymmetricKey, ciphertext: Data) {
        let recipient = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey)
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: recipient)
        return (Self.secret(shared), ephemeral.publicKey.rawRepresentation)
    }

    private static func secret(_ shared: SharedSecret) -> SymmetricKey {
        shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data(),
            sharedInfo: Data("x25519-test-kem".utf8),
            outputByteCount: 32
        )
    }
}
