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
///
/// `xWingSized` pads keys and ciphertexts to X-Wing's wire sizes, so tests
/// that reason about packet sizes behave identically with or without
/// CryptoKit's X-Wing.
struct X25519TestKEM: NoiseHybridKEM {
    static let xWingSized = X25519TestKEM(
        publicKeySize: XWingNoiseHybridKEM.publicKeyByteCount,
        ciphertextSize: XWingNoiseHybridKEM.ciphertextByteCount
    )

    var suite: UInt8 = 0x7F
    let publicKeySize: Int
    let ciphertextSize: Int
    /// When set, decapsulation returns an unrelated secret, simulating a
    /// peer whose key agreement diverged.
    var corruptDecapsulation = false

    init(publicKeySize: Int = 32, ciphertextSize: Int = 32) {
        precondition(publicKeySize >= 32 && ciphertextSize >= 32)
        self.publicKeySize = publicKeySize
        self.ciphertextSize = ciphertextSize
    }

    func generateKeyPair() throws -> NoiseHybridKEMKeyPair {
        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        let corrupt = corruptDecapsulation
        return NoiseHybridKEMKeyPair(
            publicKey: Self.padded(privateKey.publicKey.rawRepresentation, to: publicKeySize),
            decapsulate: { ciphertext in
                if corrupt { return SymmetricKey(size: .bits256) }
                let ephemeral = try Curve25519.KeyAgreement.PublicKey(
                    rawRepresentation: Data(ciphertext.prefix(32))
                )
                return Self.secret(try privateKey.sharedSecretFromKeyAgreement(with: ephemeral))
            }
        )
    }

    func encapsulate(to publicKey: Data) throws -> (sharedSecret: SymmetricKey, ciphertext: Data) {
        let recipient = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(publicKey.prefix(32)))
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: recipient)
        return (
            Self.secret(shared),
            Self.padded(ephemeral.publicKey.rawRepresentation, to: ciphertextSize)
        )
    }

    private static func padded(_ data: Data, to size: Int) -> Data {
        data + Data(count: size - data.count)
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

/// A KEM whose every output is fixed, for byte-exact known-answer vectors.
struct FixedOutputTestKEM: NoiseHybridKEM {
    let suite: UInt8
    let publicKey: Data
    let ciphertext: Data
    let sharedSecret: Data

    var publicKeySize: Int { publicKey.count }
    var ciphertextSize: Int { ciphertext.count }

    func generateKeyPair() throws -> NoiseHybridKEMKeyPair {
        let secret = sharedSecret
        return NoiseHybridKEMKeyPair(
            publicKey: publicKey,
            decapsulate: { _ in SymmetricKey(data: secret) }
        )
    }

    func encapsulate(to publicKey: Data) throws -> (sharedSecret: SymmetricKey, ciphertext: Data) {
        (SymmetricKey(data: sharedSecret), ciphertext)
    }
}
