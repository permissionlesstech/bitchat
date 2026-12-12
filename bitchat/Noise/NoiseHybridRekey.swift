//
// NoiseHybridRekey.swift
// bitchat
//
// Opt-in hybrid post-quantum upgrade for an established Noise XX session.
//
// After XX completes, the session's Noise initiator may run one X-Wing
// (ML-KEM-768 + X25519) key encapsulation inside the authenticated transport
// and mix the KEM secret into fresh transport keys:
//
//   initiator -> responder  hybridRekeyInit      (old keys)  X-Wing public key
//   responder -> initiator  hybridRekeyResponse  (old keys)  X-Wing ciphertext
//   initiator -> responder  hybridRekeyConfirm   (new keys)  keysReady
//   responder -> initiator  hybridRekeyConfirm   (new keys)  switched
//   initiator -> responder  hybridRekeyConfirm   (new keys)  switched
//
// The new keys depend on both the classical XX chaining key and the KEM
// secret, so they stay secret unless *both* X25519 and ML-KEM-768 are broken.
// A recorded session is therefore protected against later decryption by a
// quantum computer ("harvest now, decrypt later") once the upgrade finishes.
// Authentication is still the classical XX static-key authentication.
//
// See BRING_THE_NOISE.md ("Hybrid Post-Quantum Session Upgrade") for the
// full wire format and key schedule.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CryptoKit
import Foundation

// MARK: - Errors

enum NoiseHybridRekeyError: Error, Equatable {
    /// This OS has no X-Wing implementation (CryptoKit needs iOS/macOS 26).
    case unsupported
    /// The packet has the wrong version, suite, or length.
    case malformedPacket
    /// The packet uses a KEM suite that this client does not implement.
    case unsupportedSuite
    /// This Noise role may not take this step of the exchange.
    case wrongRole
    /// The session has no established transport or no rekey root.
    case notEstablished
    /// A previous upgrade has not finished switching both directions.
    case transitionInProgress
    /// The response or confirmation names no outstanding attempt.
    case unexpectedRekeyID
    /// The init repeats or predates an attempt that was already answered.
    case staleAttempt
    /// This session already switched to hybrid keys. A session upgrades at
    /// most once; the next Noise handshake starts a fresh one.
    case alreadyUpgraded
    /// The session is past its lifetime and must be renegotiated.
    case sessionExpired
}

// MARK: - KEM Abstraction

/// One ephemeral KEM key pair. The private key never leaves the closure.
struct NoiseHybridKEMKeyPair: Sendable {
    let publicKey: Data
    let decapsulate: @Sendable (Data) throws -> SymmetricKey
}

/// The hybrid KEM used by the rekey. Production uses X-Wing; tests can
/// inject a deterministic implementation to exercise the state machine on
/// any OS version.
protocol NoiseHybridKEM: Sendable {
    /// Suite identifier carried on the wire.
    var suite: UInt8 { get }
    var publicKeySize: Int { get }
    var ciphertextSize: Int { get }
    func generateKeyPair() throws -> NoiseHybridKEMKeyPair
    func encapsulate(to publicKey: Data) throws -> (sharedSecret: SymmetricKey, ciphertext: Data)
}

/// X-Wing (draft-connolly-cfrg-xwing-kem): ML-KEM-768 combined with X25519.
/// The shared secret stays secure while either component is unbroken.
struct XWingNoiseHybridKEM: NoiseHybridKEM {
    static let suiteID: UInt8 = 0x01
    /// ML-KEM-768 encapsulation key (1,184) + X25519 public key (32).
    static let publicKeyByteCount = 1216
    /// ML-KEM-768 ciphertext (1,088) + X25519 ephemeral public key (32).
    static let ciphertextByteCount = 1120

    var suite: UInt8 { Self.suiteID }
    var publicKeySize: Int { Self.publicKeyByteCount }
    var ciphertextSize: Int { Self.ciphertextByteCount }

    /// True when this OS ships CryptoKit's X-Wing implementation.
    static var isSupported: Bool {
        if #available(iOS 26.0, macOS 26.0, visionOS 26.0, *) {
            return true
        }
        return false
    }

    /// Returns the production KEM, or nil on an OS without X-Wing.
    static func makeIfSupported() -> NoiseHybridKEM? {
        isSupported ? XWingNoiseHybridKEM() : nil
    }

    func generateKeyPair() throws -> NoiseHybridKEMKeyPair {
        guard #available(iOS 26.0, macOS 26.0, visionOS 26.0, *) else {
            throw NoiseHybridRekeyError.unsupported
        }
        let privateKey = try XWingMLKEM768X25519.PrivateKey.generate()
        return NoiseHybridKEMKeyPair(
            publicKey: privateKey.publicKey.rawRepresentation,
            decapsulate: { ciphertext in
                try privateKey.decapsulate(ciphertext)
            }
        )
    }

    func encapsulate(to publicKey: Data) throws -> (sharedSecret: SymmetricKey, ciphertext: Data) {
        guard #available(iOS 26.0, macOS 26.0, visionOS 26.0, *) else {
            throw NoiseHybridRekeyError.unsupported
        }
        let key = try XWingMLKEM768X25519.PublicKey(rawRepresentation: publicKey)
        let result = try key.encapsulate()
        return (result.sharedSecret, result.encapsulated)
    }
}

// MARK: - Wire Packets

/// `hybridRekeyInit` (Noise payload `0x26`), sent by the Noise initiator.
///
/// `[version=0x01][suite][attempt: u32 BE][rekeyID: 16][publicKey]`
struct NoiseHybridRekeyInitPacket: Equatable {
    static let currentVersion: UInt8 = 1
    static let rekeyIDLength = 16
    static let headerLength = 1 + 1 + 4 + rekeyIDLength

    let suite: UInt8
    /// Strictly increasing per session; the responder answers each value
    /// once and ignores lower values that arrive late.
    let attempt: UInt32
    let rekeyID: Data
    let publicKey: Data

    func encode() -> Data {
        var data = Data(capacity: Self.headerLength + publicKey.count)
        data.append(Self.currentVersion)
        data.append(suite)
        data.appendUInt32BE(attempt)
        data.append(rekeyID)
        data.append(publicKey)
        return data
    }

    static func decode(_ data: Data, expectedPublicKeySize: Int) -> NoiseHybridRekeyInitPacket? {
        let bytes = Data(data)
        guard bytes.count == headerLength + expectedPublicKeySize,
              bytes[0] == currentVersion else {
            return nil
        }
        return NoiseHybridRekeyInitPacket(
            suite: bytes[1],
            attempt: bytes.readUInt32BE(at: 2),
            rekeyID: bytes.subdata(in: 6..<(6 + rekeyIDLength)),
            publicKey: bytes.subdata(in: headerLength..<bytes.count)
        )
    }

    /// Reads only the suite byte so callers can reject an unknown suite
    /// before they know its key size.
    static func peekSuite(_ data: Data) -> UInt8? {
        let bytes = Data(data)
        guard bytes.count >= headerLength, bytes[0] == currentVersion else { return nil }
        return bytes[1]
    }
}

/// `hybridRekeyResponse` (Noise payload `0x27`), sent by the Noise responder.
///
/// `[version=0x01][suite][rekeyID: 16][ciphertext]`
struct NoiseHybridRekeyResponsePacket: Equatable {
    static let currentVersion: UInt8 = 1
    static let headerLength = 1 + 1 + NoiseHybridRekeyInitPacket.rekeyIDLength

    let suite: UInt8
    let rekeyID: Data
    let ciphertext: Data

    func encode() -> Data {
        var data = Data(capacity: Self.headerLength + ciphertext.count)
        data.append(Self.currentVersion)
        data.append(suite)
        data.append(rekeyID)
        data.append(ciphertext)
        return data
    }

    static func decode(_ data: Data, expectedCiphertextSize: Int) -> NoiseHybridRekeyResponsePacket? {
        let bytes = Data(data)
        guard bytes.count == headerLength + expectedCiphertextSize,
              bytes[0] == currentVersion else {
            return nil
        }
        return NoiseHybridRekeyResponsePacket(
            suite: bytes[1],
            rekeyID: bytes.subdata(in: 2..<headerLength),
            ciphertext: bytes.subdata(in: headerLength..<bytes.count)
        )
    }
}

/// `hybridRekeyConfirm` (Noise payload `0x28`), always sent under the new
/// keys. A peer switches both directions when any message authenticates
/// under its pending keys; confirmations guarantee such messages exist even
/// when no chat traffic follows.
///
/// `[version=0x01][phase][rekeyID: 16]`
struct NoiseHybridRekeyConfirmPacket: Equatable {
    enum Phase: UInt8 {
        /// The sender holds the new keys but may still send ordinary
        /// traffic on the old ones (the initiator before its switch).
        case keysReady = 0x00
        /// The sender now sends only on the new keys.
        case switched = 0x01
    }

    static let currentVersion: UInt8 = 1
    static let length = 1 + 1 + NoiseHybridRekeyInitPacket.rekeyIDLength

    let phase: Phase
    let rekeyID: Data

    func encode() -> Data {
        var data = Data(capacity: Self.length)
        data.append(Self.currentVersion)
        data.append(phase.rawValue)
        data.append(rekeyID)
        return data
    }

    static func decode(_ data: Data) -> NoiseHybridRekeyConfirmPacket? {
        let bytes = Data(data)
        guard bytes.count == length,
              bytes[0] == currentVersion,
              let phase = Phase(rawValue: bytes[1]) else {
            return nil
        }
        return NoiseHybridRekeyConfirmPacket(phase: phase, rekeyID: bytes.subdata(in: 2..<length))
    }
}

// MARK: - Key Schedule

/// Derives the upgraded transport keys.
///
/// ```
/// transcript = SHA-256("bitchat-noise-hybrid-rekey-v1" || suite
///                      || attempt(u32 BE) || rekeyID
///                      || len(pk)(u32 BE) || pk || len(ct)(u32 BE) || ct
///                      || handshakeHash)
/// okm = HKDF-SHA256(ikm  = rekeyRoot || kemSharedSecret,
///                   salt = transcript,
///                   info = "bitchat-noise-hybrid-rekey-v1 keys",
///                   L    = 64)
/// initiatorToResponder = okm[0..<32]
/// responderToInitiator = okm[32..<64]
/// ```
///
/// `rekeyRoot` is the third output of the final XX `Split()` HKDF (the first
/// two outputs are the unchanged transport keys), so the result depends on
/// every XX Diffie-Hellman as well as on the KEM. A session upgrades once;
/// the root is wiped as soon as the new keys are promoted.
enum NoiseHybridRekeyKDF {
    static let transcriptLabel = Data("bitchat-noise-hybrid-rekey-v1".utf8)
    static let keyInfo = Data("bitchat-noise-hybrid-rekey-v1 keys".utf8)

    struct Keys {
        let initiatorToResponder: SymmetricKey
        let responderToInitiator: SymmetricKey
    }

    static func transcriptHash(
        suite: UInt8,
        attempt: UInt32,
        rekeyID: Data,
        publicKey: Data,
        ciphertext: Data,
        handshakeHash: Data
    ) -> Data {
        var hasher = SHA256()
        hasher.update(data: transcriptLabel)
        hasher.update(data: Data([suite]))
        var attemptBE = attempt.bigEndian
        withUnsafeBytes(of: &attemptBE) { hasher.update(bufferPointer: $0) }
        hasher.update(data: rekeyID)
        var publicKeyLength = UInt32(publicKey.count).bigEndian
        withUnsafeBytes(of: &publicKeyLength) { hasher.update(bufferPointer: $0) }
        hasher.update(data: publicKey)
        var ciphertextLength = UInt32(ciphertext.count).bigEndian
        withUnsafeBytes(of: &ciphertextLength) { hasher.update(bufferPointer: $0) }
        hasher.update(data: ciphertext)
        hasher.update(data: handshakeHash)
        return Data(hasher.finalize())
    }

    static func derive(
        rekeyRoot: SymmetricKey,
        sharedSecret: SymmetricKey,
        transcriptHash: Data
    ) -> Keys {
        var inputKeyMaterial = Data(capacity: 64)
        rekeyRoot.withUnsafeBytes { inputKeyMaterial.append(contentsOf: $0) }
        sharedSecret.withUnsafeBytes { inputKeyMaterial.append(contentsOf: $0) }
        defer {
            inputKeyMaterial.withUnsafeMutableBytes { bytes in
                _ = memset_s(bytes.baseAddress, bytes.count, 0, bytes.count)
            }
        }

        let okm = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: inputKeyMaterial),
            salt: transcriptHash,
            info: keyInfo,
            outputByteCount: 64
        )
        return okm.withUnsafeBytes { raw in
            Keys(
                initiatorToResponder: SymmetricKey(data: UnsafeRawBufferPointer(rebasing: raw[0..<32])),
                responderToInitiator: SymmetricKey(data: UnsafeRawBufferPointer(rebasing: raw[32..<64]))
            )
        }
    }
}

// MARK: - Status

/// How far a session has moved toward hybrid post-quantum keys.
enum NoiseHybridRekeyStatus: Equatable, Sendable {
    /// Keys come only from the classical XX handshake.
    case classical
    /// An exchange is running, or one direction has not switched yet.
    case upgrading
    /// Both directions use keys that mix in the hybrid KEM secret, and the
    /// peer has proven that it no longer sends on the classical keys.
    case hybrid
}

// MARK: - Data Helpers

private extension Data {
    mutating func appendUInt32BE(_ value: UInt32) {
        var bigEndian = value.bigEndian
        Swift.withUnsafeBytes(of: &bigEndian) { append(contentsOf: $0) }
    }

    /// `self` must be a zero-based copy with at least `offset + 4` bytes.
    func readUInt32BE(at offset: Int) -> UInt32 {
        (UInt32(self[offset]) << 24)
            | (UInt32(self[offset + 1]) << 16)
            | (UInt32(self[offset + 2]) << 8)
            | UInt32(self[offset + 3])
    }
}
