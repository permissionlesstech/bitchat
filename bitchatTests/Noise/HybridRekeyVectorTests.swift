//
// HybridRekeyVectorTests.swift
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

/// Replays `docs/hybrid-rekey-test-vectors.json`, which an independent
/// implementation generated from the spec in BRING_THE_NOISE.md. Both sides
/// of an upgrade run the same Swift code, so only fixed vectors catch a
/// mistake both sides would make identically: swapped key directions, a
/// dropped handshake-hash binding, or the wrong Split() output.
struct HybridRekeyVectorTests {
    static let vectorFileURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // Noise
        .deletingLastPathComponent() // bitchatTests
        .deletingLastPathComponent() // repo root
        .appendingPathComponent("docs/hybrid-rekey-test-vectors.json")

    private struct Filled: Decodable {
        let fill: String
        let length: Int
        var data: Data {
            Data(repeating: UInt8(fill, radix: 16) ?? 0, count: length)
        }
    }

    private struct Vectors: Decodable {
        struct SplitRekeyRoot: Decodable {
            let prologue: String
            let initStatic: String
            let initEphemeral: String
            let respStatic: String
            let respEphemeral: String
            let handshakePayloads: [String]
            let handshakeHash: String
            let rekeyRoot: String
        }
        struct KeySchedule: Decodable {
            let rekeyRoot: String
            let kemSharedSecret: String
            let handshakeHash: String
            let suite: UInt8
            let attempt: UInt32
            let rekeyID: String
            let kemPublicKey: Filled
            let kemCiphertext: Filled
            let transcriptHash: String
            let initiatorToResponder: String
            let responderToInitiator: String
        }
        struct Session: Decodable {
            let initStatic: String
            let initEphemeral: String
            let respStatic: String
            let respEphemeral: String
            let handshakeHash: String
            let rekeyRoot: String
            let suite: UInt8
            let rekeyID: String
            let kemPublicKey: Filled
            let kemCiphertext: Filled
            let kemSharedSecret: String
            let initPacketHeader: String
            let responsePacketHeader: String
            let initiatorKeysReadyPlaintext: String
            let initiatorKeysReadyCiphertext: String
            let responderSwitchedPlaintext: String
            let responderSwitchedCiphertext: String
            let initiatorSwitchedCiphertext: String
        }
        let splitRekeyRoot: SplitRekeyRoot
        let keySchedule: KeySchedule
        let session: Session
    }

    private func loadVectors() throws -> Vectors {
        let data = try Data(contentsOf: Self.vectorFileURL)
        return try JSONDecoder().decode(Vectors.self, from: data)
    }

    private func hex(_ string: String) throws -> Data {
        try #require(Data(hexString: string))
    }

    private func key(_ string: String) throws -> Curve25519.KeyAgreement.PrivateKey {
        try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: try hex(string))
    }

    private func bytes(_ key: SymmetricKey) -> Data {
        key.withUnsafeBytes { Data($0) }
    }

    @Test func splitRekeyRootMatchesIndependentReference() throws {
        let vector = try loadVectors().splitRekeyRoot
        let keychain = MockKeychain()
        let prologue = try hex(vector.prologue)
        let initiator = NoiseHandshakeState(
            role: .initiator,
            pattern: .XX,
            keychain: keychain,
            localStaticKey: try key(vector.initStatic),
            prologue: prologue,
            predeterminedEphemeralKey: try key(vector.initEphemeral)
        )
        let responder = NoiseHandshakeState(
            role: .responder,
            pattern: .XX,
            keychain: keychain,
            localStaticKey: try key(vector.respStatic),
            prologue: prologue,
            predeterminedEphemeralKey: try key(vector.respEphemeral)
        )
        let payloads = try vector.handshakePayloads.map(hex)
        _ = try responder.readMessage(try initiator.writeMessage(payload: payloads[0]))
        _ = try initiator.readMessage(try responder.writeMessage(payload: payloads[1]))
        _ = try responder.readMessage(try initiator.writeMessage(payload: payloads[2]))

        let initiatorTransport = try initiator.getTransportCiphersWithRekeyRoot(useExtractedNonce: false)
        let responderTransport = try responder.getTransportCiphersWithRekeyRoot(useExtractedNonce: false)
        #expect(initiatorTransport.handshakeHash.hexEncodedString() == vector.handshakeHash)
        #expect(bytes(initiatorTransport.rekeyRoot).hexEncodedString() == vector.rekeyRoot)
        #expect(bytes(responderTransport.rekeyRoot).hexEncodedString() == vector.rekeyRoot)
        // The standard transport keys are untouched: the initiator's send key
        // is the responder's receive key and vice versa.
        let probe = Data("split".utf8)
        #expect(try responderTransport.receive.decrypt(ciphertext: initiatorTransport.send.encrypt(plaintext: probe)) == probe)
        #expect(try initiatorTransport.receive.decrypt(ciphertext: responderTransport.send.encrypt(plaintext: probe)) == probe)
    }

    @Test func keyScheduleMatchesIndependentReference() throws {
        let vector = try loadVectors().keySchedule
        let transcript = NoiseHybridRekeyKDF.transcriptHash(
            suite: vector.suite,
            attempt: vector.attempt,
            rekeyID: try hex(vector.rekeyID),
            publicKey: vector.kemPublicKey.data,
            ciphertext: vector.kemCiphertext.data,
            handshakeHash: try hex(vector.handshakeHash)
        )
        #expect(transcript.hexEncodedString() == vector.transcriptHash)

        let keys = NoiseHybridRekeyKDF.derive(
            rekeyRoot: SymmetricKey(data: try hex(vector.rekeyRoot)),
            sharedSecret: SymmetricKey(data: try hex(vector.kemSharedSecret)),
            transcriptHash: transcript
        )
        #expect(bytes(keys.initiatorToResponder).hexEncodedString() == vector.initiatorToResponder)
        #expect(bytes(keys.responderToInitiator).hexEncodedString() == vector.responderToInitiator)
    }

    @Test func sessionUpgradeMatchesIndependentReferenceByteForByte() throws {
        let vector = try loadVectors().session
        let keychain = MockKeychain()
        let initStatic = try key(vector.initStatic)
        let respStatic = try key(vector.respStatic)
        let alice = NoiseSession(
            peerID: PeerID(publicKey: respStatic.publicKey.rawRepresentation),
            role: .initiator,
            keychain: keychain,
            localStaticKey: initStatic
        )
        let bob = NoiseSession(
            peerID: PeerID(publicKey: initStatic.publicKey.rawRepresentation),
            role: .responder,
            keychain: keychain,
            localStaticKey: respStatic
        )
        alice.setPredeterminedEphemeralKeyForTesting(try key(vector.initEphemeral))
        bob.setPredeterminedEphemeralKeyForTesting(try key(vector.respEphemeral))

        let msg1 = try alice.startHandshake()
        let msg2 = try #require(try bob.processHandshakeMessage(msg1))
        let msg3 = try #require(try alice.processHandshakeMessage(msg2))
        _ = try bob.processHandshakeMessage(msg3)
        #expect(alice.handshakeHashForTesting().hexEncodedString() == vector.handshakeHash)
        #expect(bob.handshakeHashForTesting().hexEncodedString() == vector.handshakeHash)
        #expect(alice.hybridRekeyRootForTesting()?.hexEncodedString() == vector.rekeyRoot)
        #expect(bob.hybridRekeyRootForTesting()?.hexEncodedString() == vector.rekeyRoot)

        let kem = FixedOutputTestKEM(
            suite: vector.suite,
            publicKey: vector.kemPublicKey.data,
            ciphertext: vector.kemCiphertext.data,
            sharedSecret: try hex(vector.kemSharedSecret)
        )
        alice.setNextHybridRekeyIDForTesting(try hex(vector.rekeyID))

        let initPacket = try alice.beginHybridRekey(using: kem)
        #expect(initPacket == (try hex(vector.initPacketHeader)) + vector.kemPublicKey.data)
        let responsePacket = try bob.respondToHybridRekey(initPacket, using: kem)
        #expect(responsePacket == (try hex(vector.responsePacketHeader)) + vector.kemCiphertext.data)

        let keysReady = try alice.completeHybridRekey(responsePacket)
        #expect(keysReady.hexEncodedString() == vector.initiatorKeysReadyCiphertext)
        #expect(try bob.decrypt(keysReady).hexEncodedString() == vector.initiatorKeysReadyPlaintext)

        let switchedPlaintext = try hex(vector.responderSwitchedPlaintext)
        let responderSwitched = try bob.encrypt(switchedPlaintext)
        #expect(responderSwitched.hexEncodedString() == vector.responderSwitchedCiphertext)
        #expect(try alice.decrypt(responderSwitched) == switchedPlaintext)

        let initiatorSwitched = try alice.encrypt(switchedPlaintext)
        #expect(initiatorSwitched.hexEncodedString() == vector.initiatorSwitchedCiphertext)
        #expect(try bob.decrypt(initiatorSwitched) == switchedPlaintext)

        #expect(alice.hybridRekeyStatus() == .hybrid)
        #expect(bob.hybridRekeyStatus() == .hybrid)
        // One upgrade per session: the root is wiped once the keys switch.
        #expect(alice.hybridRekeyRootForTesting() == nil)
        #expect(bob.hybridRekeyRootForTesting() == nil)
    }
}
