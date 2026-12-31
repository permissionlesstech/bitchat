//
// PrekeyBundleSigningKeyBindingTests.swift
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

/// A prekey bundle decides which key courier mail is sealed to, so it counts
/// only when it is signed by a key that this device's own Noise session bound
/// to the bundle's owner. A signing key that a verified contact vouched for is
/// that contact's statement about the owner, and is not enough.
@Suite("Prekey bundles need a session-bound signing key")
struct PrekeyBundleSigningKeyBindingTests {
    /// The two ways an accepted vouch stores the signing key it names.
    enum VouchStorage: CaseIterable {
        case batch
        case single
    }

    private let identityManager: SecureIdentityStateManager
    private let service: BLEService

    /// A contact this device verified, and the peer a gossiped bundle arrives from.
    private let voucherSigningKey: Curve25519.Signing.PrivateKey
    private let voucherFingerprint: String
    private let voucherPeerID: PeerID

    /// The bundle's owner. This device knows the owner's Noise key and has
    /// never completed a Noise session with them.
    private let ownerStaticKey: Curve25519.KeyAgreement.PrivateKey
    private let ownerNoiseKey: Data
    private let ownerFingerprint: String

    private let bundleSigningKey = Curve25519.Signing.PrivateKey()
    private let bundlePrekey = Curve25519.KeyAgreement.PrivateKey()
    private let bundlePrekeyID: UInt32 = 7
    private let message = "the meeting moved to the old mill"

    init() {
        let keychain = MockKeychain()
        let identityManager = SecureIdentityStateManager(keychain)
        let service = BLEService(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: identityManager,
            initializeBluetoothManagers: false
        )
        service.courierStore = CourierStore(persistsToDisk: false)
        service.prekeyBundleStore = PrekeyBundleStore(persistsToDisk: false)

        let voucherNoiseKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let voucherSigningKey = Curve25519.Signing.PrivateKey()
        let voucherFingerprint = voucherNoiseKey.sha256Fingerprint()
        identityManager.applyAuthenticatedPeerState(
            fingerprint: voucherFingerprint,
            noisePublicKey: voucherNoiseKey,
            signingPublicKey: voucherSigningKey.publicKey.rawRepresentation,
            markPrivateMediaCapable: false
        )
        identityManager.setVerified(fingerprint: voucherFingerprint, verified: true)

        let ownerStaticKey = Curve25519.KeyAgreement.PrivateKey()
        let ownerNoiseKey = ownerStaticKey.publicKey.rawRepresentation

        self.identityManager = identityManager
        self.service = service
        self.voucherSigningKey = voucherSigningKey
        self.voucherFingerprint = voucherFingerprint
        self.voucherPeerID = PeerID(publicKey: voucherNoiseKey)
        self.ownerStaticKey = ownerStaticKey
        self.ownerNoiseKey = ownerNoiseKey
        self.ownerFingerprint = ownerNoiseKey.sha256Fingerprint()
    }

    // MARK: - Tests

    @Test(
        "A bundle signed with a key that only a vouch supplied is not accepted",
        arguments: VouchStorage.allCases
    )
    func bundleUnderVouchedSigningKeyIsNotUsedForSealing(storage: VouchStorage) throws {
        try vouchForBundleSigningKey(storage: storage)
        let packet = try bundlePacket()

        #expect(!deliver(packet))

        // No bundle was accepted, so the mail is sealed to the owner's static
        // key: the owner opens it, and the holder of the bundle's prekey does not.
        let envelope = try #require(service.sealBridgeCourierEnvelope(
            message,
            messageID: "vouched-key-\(storage)",
            recipientNoiseKey: ownerNoiseKey
        ))
        #expect(envelope.prekeyID == nil)
        #expect(opens(envelope, with: ownerStaticKey, prologue: staticSealPrologue))
        #expect(!opens(envelope, with: bundlePrekey, prologue: prekeySealPrologue))
    }

    @Test("A bundle signed with a key that a Noise session bound is accepted")
    func bundleUnderSessionBoundSigningKeyIsUsedForSealing() throws {
        // An earlier vouch for the same key does not get in the way.
        try vouchForBundleSigningKey(storage: .batch)
        bindBundleSigningKeyFromSession()
        let packet = try bundlePacket()

        #expect(deliver(packet))

        let envelope = try #require(service.sealBridgeCourierEnvelope(
            message,
            messageID: "session-bound-key",
            recipientNoiseKey: ownerNoiseKey
        ))
        #expect(envelope.prekeyID == bundlePrekeyID)
        #expect(opens(envelope, with: bundlePrekey, prologue: prekeySealPrologue))
    }

    @Test("A bundle that waited under a vouched key is taken up when a Noise session binds that key")
    func waitingBundleIsAcceptedOnceSessionBindsItsSigningKey() throws {
        try vouchForBundleSigningKey(storage: .batch)
        let packet = try bundlePacket()
        #expect(!deliver(packet))

        bindBundleSigningKeyFromSession()
        let ownerPeerID = PeerID(publicKey: ownerNoiseKey)
        service.onEngine { service.engine.drainPendingPrekeyBundles(for: ownerPeerID) }

        let envelope = try #require(service.sealBridgeCourierEnvelope(
            message,
            messageID: "waiting-bundle",
            recipientNoiseKey: ownerNoiseKey
        ))
        #expect(envelope.prekeyID == bundlePrekeyID)
    }

    @Test("A bundle cached while the owner's signing key is only vouched for is left unused")
    func cachedBundleIsUnusedWhileSigningKeyIsOnlyVouched() throws {
        // What an older build left behind: it accepted the bundle under the vouched key.
        try vouchForBundleSigningKey(storage: .batch)
        let bundle = try signedBundle()
        #expect(service.prekeyBundleStore.ingest(bundle, signingPublicKey: bundleSigningKey.publicKey.rawRepresentation))

        let envelope = try #require(service.sealBridgeCourierEnvelope(
            message,
            messageID: "cached-bundle-vouched",
            recipientNoiseKey: ownerNoiseKey
        ))
        #expect(envelope.prekeyID == nil)
        #expect(opens(envelope, with: ownerStaticKey, prologue: staticSealPrologue))

        // The bundle is used again once a Noise session binds the key that signed it.
        bindBundleSigningKeyFromSession()
        let laterEnvelope = try #require(service.sealBridgeCourierEnvelope(
            message,
            messageID: "cached-bundle-session-bound",
            recipientNoiseKey: ownerNoiseKey
        ))
        #expect(laterEnvelope.prekeyID == bundlePrekeyID)
    }

    // MARK: - Helpers

    /// The verified contact vouches for the owner with the key that signs the
    /// bundle, stored the way an accepted vouch is.
    private func vouchForBundleSigningKey(storage: VouchStorage) throws {
        let now = Date()
        let ownerFingerprintData = try #require(Data(hexString: ownerFingerprint))
        let attestation = try #require(VouchAttestation.build(
            voucheeFingerprint: ownerFingerprintData,
            voucheeSigningKey: bundleSigningKey.publicKey.rawRepresentation,
            timestampMs: UInt64(now.timeIntervalSince1970 * 1000),
            sign: { try? voucherSigningKey.signature(for: $0) }
        ))
        #expect(attestation.verifySignature(voucherSigningKey: voucherSigningKey.publicKey.rawRepresentation))

        switch storage {
        case .batch:
            let accepted = identityManager.recordVouchesAndBindSigningKeys(
                [(
                    voucheeFingerprint: attestation.voucheeFingerprintHex.lowercased(),
                    signingKey: attestation.voucheeSigningKey,
                    timestamp: attestation.timestamp
                )],
                voucherFingerprint: voucherFingerprint,
                now: now
            )
            #expect(accepted == 1)
        case .single:
            #expect(identityManager.recordVouch(
                voucheeFingerprint: ownerFingerprint,
                voucherFingerprint: voucherFingerprint,
                timestamp: attestation.timestamp
            ))
            identityManager.bindVouchedSigningPublicKey(attestation.voucheeSigningKey, fingerprint: ownerFingerprint)
        }
        #expect(identityManager.isVouched(fingerprint: ownerFingerprint))
    }

    /// What a completed Noise session with the owner stores.
    private func bindBundleSigningKeyFromSession() {
        identityManager.applyAuthenticatedPeerState(
            fingerprint: ownerFingerprint,
            noisePublicKey: ownerNoiseKey,
            signingPublicKey: bundleSigningKey.publicKey.rawRepresentation,
            markPrivateMediaCapable: false
        )
    }

    /// A bundle for the owner with one prekey, signed with `bundleSigningKey`.
    private func signedBundle() throws -> PrekeyBundle {
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let prekeys = [PrekeyBundle.Prekey(id: bundlePrekeyID, publicKey: bundlePrekey.publicKey.rawRepresentation)]
        let unsigned = PrekeyBundle(
            noiseStaticPublicKey: ownerNoiseKey,
            prekeys: prekeys,
            generatedAt: nowMs,
            signature: Data()
        )
        return PrekeyBundle(
            noiseStaticPublicKey: ownerNoiseKey,
            prekeys: prekeys,
            generatedAt: nowMs,
            signature: try bundleSigningKey.signature(for: unsigned.signableBytes())
        )
    }

    /// That bundle as a gossiped packet from the owner, signed with the same key.
    private func bundlePacket() throws -> BitchatPacket {
        let bundle = try signedBundle()
        let senderID = try #require(Data(hexString: PeerID(publicKey: ownerNoiseKey).id))
        let payload = try #require(bundle.encode())
        var packet = BitchatPacket(
            type: MessageType.prekeyBundle.rawValue,
            senderID: senderID,
            recipientID: nil,
            timestamp: bundle.generatedAt,
            payload: payload,
            signature: nil,
            ttl: 7
        )
        let signedBytes = try #require(packet.toBinaryDataForSigning())
        packet.signature = try bundleSigningKey.signature(for: signedBytes)
        return packet
    }

    /// Hands the bundle to the service on its engine queue, as a relayed copy from the voucher.
    private func deliver(_ packet: BitchatPacket) -> Bool {
        service.onEngine { service.engine.handlePrekeyBundle(packet, from: voucherPeerID) }
    }

    private var staticSealPrologue: Data {
        Data("bitchat-courier-v1".utf8)
    }

    private var prekeySealPrologue: Data {
        var prologue = Data("bitchat-prekey-v2".utf8)
        withUnsafeBytes(of: bundlePrekeyID.bigEndian) { prologue.append(contentsOf: $0) }
        prologue.append(ownerNoiseKey)
        return prologue
    }

    /// Whether the holder of `privateKey` can read `message` out of the envelope.
    private func opens(
        _ envelope: CourierEnvelope,
        with privateKey: Curve25519.KeyAgreement.PrivateKey,
        prologue: Data
    ) -> Bool {
        let responder = NoiseHandshakeState(
            role: .responder,
            pattern: .X,
            keychain: MockKeychain(),
            localStaticKey: privateKey,
            prologue: prologue
        )
        guard let plaintext = try? responder.readMessage(envelope.ciphertext) else { return false }
        return plaintext.range(of: Data(message.utf8)) != nil
    }
}
