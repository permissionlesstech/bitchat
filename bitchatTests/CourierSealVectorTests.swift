//
// CourierSealVectorTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation
import Testing
@testable import bitchat

/// Pins the courier seal against the `seal` section of
/// `docs/courier-test-vectors.json`, so another implementation can check its
/// seal without running this app.
///
/// The round-trip tests in `NoiseCourierTests` and `NoisePrekeyTests` seal and
/// open with the same code, so a change made to both sides at once still
/// passes them. These tests compare against fixed bytes instead. They live in
/// the app test target because the Noise code does, unlike `CourierVectorTests`
/// in BitFoundation.
struct CourierSealVectorTests {

    // MARK: Loading the published vectors

    private static let vectorFileURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // bitchatTests
        .deletingLastPathComponent()  // repo root
        .appendingPathComponent("docs/courier-test-vectors.json")

    struct Seal: Decodable {
        struct Variant: Decodable {
            let prologueUTF8: String?
            let prekeyID: UInt32?
            let recipientStaticPublic: String?
            let prologue: String
            let recipientPrivate: String
            let recipientPublic: String
            let ephemeralPrivate: String
            let ephemeralPublic: String
            let sealedLength: Int
            let sealed: String
        }
        let senderStaticPrivate: String
        let senderStaticPublic: String
        let payloadUTF8: String
        let payload: String
        let staticKey: Variant
        let prekey: Variant

        func variant(_ name: String) -> Variant {
            name == "prekey" ? prekey : staticKey
        }
    }

    private struct File: Decodable {
        let seal: Seal
    }

    private static func loadSeal() throws -> Seal {
        let data = try Data(contentsOf: vectorFileURL)
        return try JSONDecoder().decode(File.self, from: data).seal
    }

    private static func bytes(_ hex: String) throws -> Data {
        try #require(Data(hexString: hex), "not hex: \(hex)")
    }

    private static func privateKey(_ hex: String) throws -> Curve25519.KeyAgreement.PrivateKey {
        try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes(hex))
    }

    /// The prekey prologue as the published file describes it.
    private static func prekeyPrologue(id: UInt32, recipientStaticKey: Data) -> Data {
        Data("bitchat-prekey-v2".utf8) + withUnsafeBytes(of: id.bigEndian) { Data($0) } + recipientStaticKey
    }

    /// A responder built only from what the published file says: the
    /// recipient's private key and the prologue.
    private static func openAsPublished(_ sealed: Data, _ variant: Seal.Variant) throws -> (payload: Data, sender: Data?) {
        let responder = NoiseHandshakeState(
            role: .responder,
            pattern: .X,
            keychain: MockKeychain(),
            localStaticKey: try privateKey(variant.recipientPrivate),
            prologue: try bytes(variant.prologue)
        )
        let payload = try responder.readMessage(sealed)
        return (payload, responder.getRemoteStaticPublicKey()?.rawRepresentation)
    }

    // MARK: The published file is self-consistent

    @Test func publishedValuesAgreeWithEachOther() throws {
        let seal = try Self.loadSeal()
        #expect(try Self.privateKey(seal.senderStaticPrivate).publicKey.rawRepresentation
            == Self.bytes(seal.senderStaticPublic))
        #expect(try Self.bytes(seal.payload) == Data(seal.payloadUTF8.utf8))

        let recipientStaticPublic = try #require(seal.prekey.recipientStaticPublic)
        #expect(recipientStaticPublic == seal.staticKey.recipientPublic)
        #expect(recipientStaticPublic != seal.prekey.recipientPublic, "a prologue ending in the prekey must not match")
        #expect(try Self.bytes(seal.prekey.prologue) == Self.prekeyPrologue(
            id: try #require(seal.prekey.prekeyID),
            recipientStaticKey: Self.bytes(recipientStaticPublic)
        ))
        #expect(try Self.bytes(seal.staticKey.prologue) == Data(try #require(seal.staticKey.prologueUTF8).utf8))

        for variant in [seal.staticKey, seal.prekey] {
            #expect(try Self.privateKey(variant.recipientPrivate).publicKey.rawRepresentation
                == Self.bytes(variant.recipientPublic))
            #expect(try Self.privateKey(variant.ephemeralPrivate).publicKey.rawRepresentation
                == Self.bytes(variant.ephemeralPublic))
            let sealed = try Self.bytes(variant.sealed)
            // e.public || encrypted static || encrypted payload
            #expect(sealed.count == variant.sealedLength)
            #expect(sealed.count == 32 + (32 + 16) + (try Self.bytes(seal.payload)).count + 16)
            #expect(sealed.prefix(32) == (try Self.bytes(variant.ephemeralPublic)))
        }
    }

    // MARK: Sealing reproduces the bytes

    @Test(arguments: ["staticKey", "prekey"])
    func sealingWithThePublishedEphemeralKeyReproducesTheBytes(variantName: String) throws {
        let seal = try Self.loadSeal()
        let variant = seal.variant(variantName)
        let initiator = NoiseHandshakeState(
            role: .initiator,
            pattern: .X,
            keychain: MockKeychain(),
            localStaticKey: try Self.privateKey(seal.senderStaticPrivate),
            remoteStaticKey: try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Self.bytes(variant.recipientPublic)),
            prologue: try Self.bytes(variant.prologue),
            predeterminedEphemeralKey: try Self.privateKey(variant.ephemeralPrivate)
        )
        let sealed = try initiator.writeMessage(payload: Self.bytes(seal.payload))
        #expect(sealed.hexEncodedString() == variant.sealed)
    }

    // MARK: The published seals open

    /// Opens the published bytes themselves, without `LocalPrekeyStore`, so
    /// the prekey seal is opened as well as reproduced.
    @Test(arguments: ["staticKey", "prekey"])
    func publishedSealOpensWithThePublishedKeyAndPrologue(variantName: String) throws {
        let seal = try Self.loadSeal()
        let variant = seal.variant(variantName)
        let opened = try Self.openAsPublished(try Self.bytes(variant.sealed), variant)
        #expect(opened.payload == (try Self.bytes(seal.payload)))
        #expect(opened.sender == (try Self.bytes(seal.senderStaticPublic)))
    }

    // MARK: The app's own seal and open agree with the file

    @Test func appOpensThePublishedStaticKeySeal() throws {
        let seal = try Self.loadSeal()
        let keychain = MockKeychain()
        #expect(keychain.saveIdentityKey(try Self.bytes(seal.staticKey.recipientPrivate), forKey: "noiseStaticKey"))
        let recipient = NoiseEncryptionService(keychain: keychain)
        #expect(recipient.getStaticPublicKeyData() == (try Self.bytes(seal.staticKey.recipientPublic)))

        let opened = try recipient.openCourierPayload(Self.bytes(seal.staticKey.sealed))
        #expect(opened.payload == (try Self.bytes(seal.payload)))
        #expect(opened.senderStaticKey == (try Self.bytes(seal.senderStaticPublic)))
    }

    /// `openPrekeyPayload` needs a prekey from the app's own store, so this
    /// seals to one of those, with the prologue the published file describes.
    @Test func appOpensAPrekeySealMadeWithThePublishedPrologue() throws {
        let seal = try Self.loadSeal()
        let payload = try Self.bytes(seal.payload)
        let recipient = NoiseEncryptionService(keychain: MockKeychain())
        // Not ID 0, which reads the same in either byte order.
        let prekey = try #require(recipient.currentPrekeyBundle()?.prekeys.first { $0.id != 0 })
        let initiator = NoiseHandshakeState(
            role: .initiator,
            pattern: .X,
            keychain: MockKeychain(),
            localStaticKey: try Self.privateKey(seal.senderStaticPrivate),
            remoteStaticKey: try Curve25519.KeyAgreement.PublicKey(rawRepresentation: prekey.publicKey),
            prologue: Self.prekeyPrologue(id: prekey.id, recipientStaticKey: recipient.getStaticPublicKeyData())
        )

        let opened = try recipient.openPrekeyPayload(initiator.writeMessage(payload: payload), prekeyID: prekey.id)
        #expect(opened.payload == payload)
        #expect(opened.senderStaticKey == (try Self.bytes(seal.senderStaticPublic)))
    }

    /// The app's seal uses a fresh ephemeral key, so its bytes differ from the
    /// file's. A responder that knows only the published prologue and key must
    /// still open it, which pins the prologues the app really uses.
    @Test(arguments: ["staticKey", "prekey"])
    func appSealOpensWithThePublishedPrologue(variantName: String) throws {
        let seal = try Self.loadSeal()
        let variant = seal.variant(variantName)
        let keychain = MockKeychain()
        #expect(keychain.saveIdentityKey(try Self.bytes(seal.senderStaticPrivate), forKey: "noiseStaticKey"))
        let sender = NoiseEncryptionService(keychain: keychain)
        let payload = try Self.bytes(seal.payload)
        let recipientPublic = try Self.bytes(variant.recipientPublic)

        let sealed: Data
        if let prekeyID = variant.prekeyID {
            sealed = try sender.sealPrekeyPayload(
                payload,
                recipientPrekey: PrekeyBundle.Prekey(id: prekeyID, publicKey: recipientPublic),
                recipientStaticKey: Self.bytes(try #require(variant.recipientStaticPublic))
            )
        } else {
            sealed = try sender.sealCourierPayload(payload, recipientStaticKey: recipientPublic)
        }
        #expect(sealed.count == variant.sealedLength)
        #expect(sealed.hexEncodedString() != variant.sealed, "a fresh ephemeral key gives different bytes")

        let opened = try Self.openAsPublished(sealed, variant)
        #expect(opened.payload == payload)
        #expect(opened.sender == (try Self.bytes(seal.senderStaticPublic)))
    }
}
