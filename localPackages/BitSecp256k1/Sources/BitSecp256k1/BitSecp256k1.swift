import CLibSecp256k1
import Foundation
#if canImport(Security)
import Security
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Minimal Swift wrapper over upstream libsecp256k1 providing only the
/// BIP-340 Schnorr and compressed-point ECDH operations BitChat uses for Nostr.
public enum BitSecp256k1 {
    public enum Error: Swift.Error, Equatable, Sendable {
        case invalidPrivateKey
        case invalidPublicKey
        case invalidAuxiliaryRandomness
        case randomGenerationFailed
        case cryptographicFailure
    }

    /// Process-wide randomized secp256k1 context.
    /// Read-only operations on a constructed context are thread-safe per libsecp256k1.
    private nonisolated(unsafe) static let sharedContext: OpaquePointer = {
        guard let ctx = secp256k1_context_create(UInt32(SECP256K1_CONTEXT_NONE)) else {
            preconditionFailure("Failed to create secp256k1 context")
        }
        var seed = [UInt8](repeating: 0, count: 32)
        defer { wipe(&seed) }
        precondition(fillRandomBytes(&seed), "Failed to generate secp256k1 context seed")
        precondition(
            secp256k1_context_randomize(ctx, &seed) == 1,
            "Failed to randomize secp256k1 context"
        )
        return ctx
    }()

    /// BIP-340 Schnorr signing key backed by a validated 32-byte secp256k1 scalar.
    public struct SchnorrPrivateKey: Equatable, Sendable {
        /// Reference-counted secret storage whose `deinit` deterministically wipes
        /// both the 32-byte raw scalar and the precomputed `secp256k1_keypair`
        /// using `memset_s` (or `explicit_bzero` on Linux).
        ///
        /// Thread-safety: `rawBytes` and `keypair` are initialized once in `init`
        /// and only read thereafter until `deinit` (when ARC guarantees sole ownership).
        private final class Storage: @unchecked Sendable {
            let rawBytes: UnsafeMutableBufferPointer<UInt8>
            var keypair: secp256k1_keypair

            init(rawBytes: [UInt8], keypair: secp256k1_keypair) {
                let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: rawBytes.count)
                _ = buffer.initialize(from: rawBytes)
                self.rawBytes = buffer
                self.keypair = keypair
            }

            deinit {
                BitSecp256k1.wipeRaw(rawBytes.baseAddress, count: rawBytes.count)
                rawBytes.deallocate()
                BitSecp256k1.wipeValue(&keypair)
            }
        }

        private let storage: Storage
        public let xonlyPublicKey: Data

        /// Returns a fresh copy of the 32-byte raw secp256k1 private scalar.
        public var dataRepresentation: Data {
            Data(buffer: storage.rawBytes)
        }

        public static func == (lhs: SchnorrPrivateKey, rhs: SchnorrPrivateKey) -> Bool {
            BitSecp256k1.constantTimeEqual(lhs.storage.rawBytes, rhs.storage.rawBytes)
        }

        /// Generates a fresh random secp256k1 private key using the OS CSPRNG.
        public init() throws {
            var bytes = [UInt8](repeating: 0, count: 32)
            defer { BitSecp256k1.wipe(&bytes) }
            for _ in 0..<16 {
                guard BitSecp256k1.fillRandomBytes(&bytes) else {
                    throw BitSecp256k1.Error.randomGenerationFailed
                }
                if secp256k1_ec_seckey_verify(BitSecp256k1.sharedContext, bytes) == 1 {
                    try self.init(validatedSecretBytes: bytes)
                    return
                }
            }
            throw BitSecp256k1.Error.cryptographicFailure
        }

        /// Initializes from an existing 32-byte raw secp256k1 private scalar.
        public init(dataRepresentation: Data) throws {
            guard dataRepresentation.count == 32 else {
                throw BitSecp256k1.Error.invalidPrivateKey
            }
            var bytes = [UInt8](dataRepresentation)
            defer { BitSecp256k1.wipe(&bytes) }
            guard secp256k1_ec_seckey_verify(BitSecp256k1.sharedContext, bytes) == 1 else {
                throw BitSecp256k1.Error.invalidPrivateKey
            }
            try self.init(validatedSecretBytes: bytes)
        }

        private init(validatedSecretBytes bytes: [UInt8]) throws {
            let ctx = BitSecp256k1.sharedContext
            var keypair = secp256k1_keypair()
            defer { BitSecp256k1.wipeValue(&keypair) }
            guard secp256k1_keypair_create(ctx, &keypair, bytes) == 1 else {
                throw BitSecp256k1.Error.invalidPrivateKey
            }
            var xonly = secp256k1_xonly_pubkey()
            guard secp256k1_keypair_xonly_pub(ctx, &xonly, nil, &keypair) == 1 else {
                throw BitSecp256k1.Error.cryptographicFailure
            }
            var out = [UInt8](repeating: 0, count: 32)
            guard secp256k1_xonly_pubkey_serialize(ctx, &out, &xonly) == 1 else {
                throw BitSecp256k1.Error.cryptographicFailure
            }
            self.storage = Storage(rawBytes: bytes, keypair: keypair)
            self.xonlyPublicKey = Data(out)
        }

        /// Produces a 64-byte BIP-340 Schnorr signature using caller-supplied
        /// 32-byte auxiliary randomness.
        public func sign(message: [UInt8], auxiliaryRand: [UInt8]) throws -> Data {
            guard auxiliaryRand.count == 32 else {
                throw BitSecp256k1.Error.invalidAuxiliaryRandomness
            }
            let ctx = BitSecp256k1.sharedContext
            var aux = auxiliaryRand
            var keypair = storage.keypair
            defer {
                BitSecp256k1.wipe(&aux)
                BitSecp256k1.wipeValue(&keypair)
            }
            var signature = [UInt8](repeating: 0, count: 64)
            let ok: Int32 = aux.withUnsafeMutableBytes { auxPtr in
                var extra = secp256k1_schnorrsig_extraparams(
                    magic: (0xDA, 0x6F, 0xB3, 0x8C),
                    noncefp: nil,
                    ndata: auxPtr.baseAddress
                )
                return message.withUnsafeBytes { msgPtr in
                    secp256k1_schnorrsig_sign_custom(
                        ctx,
                        &signature,
                        msgPtr.bindMemory(to: UInt8.self).baseAddress,
                        message.count,
                        &keypair,
                        &extra
                    )
                }
            }
            guard ok == 1 else {
                throw BitSecp256k1.Error.cryptographicFailure
            }
            return Data(signature)
        }
    }

    /// Verifies a 64-byte BIP-340 Schnorr signature against a 32-byte x-only public key.
    public static func verifySchnorr(
        signature: Data,
        message: [UInt8],
        xonlyPublicKey: Data
    ) -> Bool {
        message.withUnsafeBytes { msgPtr in
            verifySchnorr(signature: signature, messageBytes: msgPtr, xonlyPublicKey: xonlyPublicKey)
        }
    }

    /// Zero-copy buffer overload for BIP-340 Schnorr verification.
    public static func verifySchnorr(
        signature: Data,
        messageBytes: UnsafeRawBufferPointer,
        xonlyPublicKey: Data
    ) -> Bool {
        guard signature.count == 64, xonlyPublicKey.count == 32 else {
            return false
        }
        let ctx = sharedContext
        var pubkey = secp256k1_xonly_pubkey()
        let parsed = xonlyPublicKey.withUnsafeBytes { pubPtr -> Int32 in
            guard let base = pubPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return secp256k1_xonly_pubkey_parse(ctx, &pubkey, base)
        }
        guard parsed == 1 else { return false }
        return signature.withUnsafeBytes { sigPtr in
            guard let sigBase = sigPtr.bindMemory(to: UInt8.self).baseAddress else { return false }
            return secp256k1_schnorrsig_verify(
                ctx,
                sigBase,
                messageBytes.bindMemory(to: UInt8.self).baseAddress,
                messageBytes.count,
                &pubkey
            ) == 1
        }
    }

    /// Computes a secp256k1 ECDH shared secret serialized as the raw 33-byte SEC1
    /// compressed EC point (`0x02`/`0x03` || X), matching `P256K.KeyAgreement` `.compressed`.
    public static func ecdhCompressed(
        privateKey: Data,
        compressedPublicKey: Data
    ) throws -> Data {
        guard privateKey.count == 32 else {
            throw Error.invalidPrivateKey
        }
        guard compressedPublicKey.count == 33 else {
            throw Error.invalidPublicKey
        }
        let ctx = sharedContext
        var pubkey = secp256k1_pubkey()
        let parsed = compressedPublicKey.withUnsafeBytes { pubPtr -> Int32 in
            guard let base = pubPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return secp256k1_ec_pubkey_parse(ctx, &pubkey, base, compressedPublicKey.count)
        }
        guard parsed == 1 else {
            throw Error.invalidPublicKey
        }

        var secret = [UInt8](privateKey)
        defer { wipe(&secret) }
        guard secp256k1_ec_seckey_verify(ctx, secret) == 1 else {
            throw Error.invalidPrivateKey
        }

        var shared = [UInt8](repeating: 0, count: 33)
        let ok = secp256k1_ecdh(ctx, &shared, &pubkey, secret, ecdhCompressedPointHash, nil)
        guard ok == 1 else {
            wipe(&shared)
            throw Error.cryptographicFailure
        }
        let result = Data(shared)
        wipe(&shared)
        return result
    }

    /// Computes a NIP-44 compliant secp256k1 ECDH shared X coordinate (32 bytes)
    /// from a 32-byte private key and a 32-byte x-only public key (lifted with even Y `0x02`).
    public static func ecdhXOnly(
        privateKey: Data,
        xonlyPublicKey: Data
    ) throws -> Data {
        guard privateKey.count == 32 else {
            throw Error.invalidPrivateKey
        }
        guard xonlyPublicKey.count == 32 else {
            throw Error.invalidPublicKey
        }
        var compressed = Data(capacity: 33)
        compressed.append(0x02)
        compressed.append(xonlyPublicKey)

        let ctx = sharedContext
        var pubkey = secp256k1_pubkey()
        let parsed = compressed.withUnsafeBytes { pubPtr -> Int32 in
            guard let base = pubPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return secp256k1_ec_pubkey_parse(ctx, &pubkey, base, 33)
        }
        guard parsed == 1 else {
            throw Error.invalidPublicKey
        }

        var secret = [UInt8](privateKey)
        defer { wipe(&secret) }
        guard secp256k1_ec_seckey_verify(ctx, secret) == 1 else {
            throw Error.invalidPrivateKey
        }

        var sharedX = [UInt8](repeating: 0, count: 32)
        let ok = secp256k1_ecdh(ctx, &sharedX, &pubkey, secret, ecdhRawXHash, nil)
        guard ok == 1 else {
            wipe(&sharedX)
            throw Error.cryptographicFailure
        }
        let result = Data(sharedX)
        wipe(&sharedX)
        return result
    }

    // MARK: - Elliptic Curve Point & Scalar Operations (BDHKE / Cashu NUT-00 & NUT-12)

    /// Returns whether `data` is a valid 33-byte SEC1 compressed secp256k1 public key point.
    public static func isValidCompressedPublicKey(_ data: Data) -> Bool {
        guard data.count == 33 else { return false }
        var pubkey = secp256k1_pubkey()
        return data.withUnsafeBytes { ptr -> Bool in
            guard let base = ptr.bindMemory(to: UInt8.self).baseAddress else { return false }
            return secp256k1_ec_pubkey_parse(sharedContext, &pubkey, base, 33) == 1
        }
    }

    /// Returns whether `scalar` is a valid 32-byte non-zero secp256k1 scalar (< curve order n).
    public static func isValidPrivateKey(_ scalar: Data) -> Bool {
        guard scalar.count == 32 else { return false }
        var bytes = [UInt8](scalar)
        defer { wipe(&bytes) }
        return secp256k1_ec_seckey_verify(sharedContext, bytes) == 1
    }

    /// Derives the 33-byte SEC1 compressed public key (`scalar * G`) from a 32-byte scalar.
    public static func publicKeyFromPrivateKey(_ privateKey: Data) throws -> Data {
        guard privateKey.count == 32 else { throw Error.invalidPrivateKey }
        var secret = [UInt8](privateKey)
        defer { wipe(&secret) }
        let ctx = sharedContext
        guard secp256k1_ec_seckey_verify(ctx, secret) == 1 else {
            throw Error.invalidPrivateKey
        }
        var pubkey = secp256k1_pubkey()
        guard secp256k1_ec_pubkey_create(ctx, &pubkey, secret) == 1 else {
            throw Error.cryptographicFailure
        }
        return try serializeCompressed(&pubkey)
    }

    /// Serializes a 33-byte SEC1 compressed secp256k1 point to its 65-byte SEC1
    /// uncompressed representation (`0x04 || X || Y`), as required by Cashu NUT-12 `hash_e`.
    public static func publicKeyUncompressed(_ compressedPublicKey: Data) throws -> Data {
        var pubkey = try parseCompressed(compressedPublicKey)
        var out = [UInt8](repeating: 0, count: 65)
        var outLen = 65
        let ok = secp256k1_ec_pubkey_serialize(
            sharedContext,
            &out,
            &outLen,
            &pubkey,
            UInt32(SECP256K1_EC_UNCOMPRESSED)
        )
        guard ok == 1, outLen == 65 else {
            throw Error.cryptographicFailure
        }
        return Data(out)
    }

    /// Computes `scalar * point` returning the 33-byte SEC1 compressed result.
    public static func publicKeyTweakMul(_ compressedPublicKey: Data, scalar: Data) throws -> Data {
        guard scalar.count == 32 else { throw Error.invalidPrivateKey }
        var pubkey = try parseCompressed(compressedPublicKey)
        var tweak = [UInt8](scalar)
        defer { wipe(&tweak) }
        let ctx = sharedContext
        guard secp256k1_ec_seckey_verify(ctx, tweak) == 1 else {
            throw Error.invalidPrivateKey
        }
        guard secp256k1_ec_pubkey_tweak_mul(ctx, &pubkey, tweak) == 1 else {
            throw Error.cryptographicFailure
        }
        return try serializeCompressed(&pubkey)
    }

    /// Negates a 33-byte SEC1 compressed point (`-point`).
    public static func publicKeyNegate(_ compressedPublicKey: Data) throws -> Data {
        var pubkey = try parseCompressed(compressedPublicKey)
        guard secp256k1_ec_pubkey_negate(sharedContext, &pubkey) == 1 else {
            throw Error.cryptographicFailure
        }
        return try serializeCompressed(&pubkey)
    }

    /// Adds two or more 33-byte SEC1 compressed points (`P1 + P2 + ...`).
    public static func publicKeyCombine(_ compressedPublicKeys: [Data]) throws -> Data {
        guard !compressedPublicKeys.isEmpty else {
            throw Error.invalidPublicKey
        }
        var parsed = try compressedPublicKeys.map { try parseCompressed($0) }
        var combined = secp256k1_pubkey()
        let ok: Int32 = parsed.withUnsafeMutableBufferPointer { buf in
            guard let bufBase = buf.baseAddress else { return 0 }
            var ptrs: [UnsafePointer<secp256k1_pubkey>?] = (0..<buf.count).map {
                UnsafePointer(bufBase.advanced(by: $0))
            }
            return ptrs.withUnsafeMutableBufferPointer { ptrBuf in
                guard let ptrBase = ptrBuf.baseAddress else { return 0 }
                return secp256k1_ec_pubkey_combine(sharedContext, &combined, ptrBase, ptrBuf.count)
            }
        }
        guard ok == 1 else {
            throw Error.cryptographicFailure
        }
        return try serializeCompressed(&combined)
    }

    /// Computes `(a + b) mod n` on 32-byte scalars.
    public static func privateKeyTweakAdd(_ scalar: Data, tweak: Data) throws -> Data {
        guard scalar.count == 32, tweak.count == 32 else { throw Error.invalidPrivateKey }
        var out = [UInt8](scalar)
        var t = [UInt8](tweak)
        defer {
            wipe(&out)
            wipe(&t)
        }
        guard secp256k1_ec_seckey_tweak_add(sharedContext, &out, t) == 1 else {
            throw Error.cryptographicFailure
        }
        return Data(out)
    }

    /// Computes `(a * b) mod n` on 32-byte scalars.
    public static func privateKeyTweakMul(_ scalar: Data, tweak: Data) throws -> Data {
        guard scalar.count == 32, tweak.count == 32 else { throw Error.invalidPrivateKey }
        var out = [UInt8](scalar)
        var t = [UInt8](tweak)
        defer {
            wipe(&out)
            wipe(&t)
        }
        guard secp256k1_ec_seckey_tweak_mul(sharedContext, &out, t) == 1 else {
            throw Error.cryptographicFailure
        }
        return Data(out)
    }

    private static func parseCompressed(_ data: Data) throws -> secp256k1_pubkey {
        guard data.count == 33 else { throw Error.invalidPublicKey }
        var pubkey = secp256k1_pubkey()
        let ok = data.withUnsafeBytes { ptr -> Int32 in
            guard let base = ptr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return secp256k1_ec_pubkey_parse(sharedContext, &pubkey, base, 33)
        }
        guard ok == 1 else { throw Error.invalidPublicKey }
        return pubkey
    }

    private static func serializeCompressed(_ pubkey: inout secp256k1_pubkey) throws -> Data {
        var out = [UInt8](repeating: 0, count: 33)
        var outLen = 33
        let ok = secp256k1_ec_pubkey_serialize(
            sharedContext,
            &out,
            &outLen,
            &pubkey,
            UInt32(SECP256K1_EC_COMPRESSED)
        )
        guard ok == 1, outLen == 33 else {
            throw Error.cryptographicFailure
        }
        return Data(out)
    }

    private static let ecdhRawXHash: @convention(c) (
        UnsafeMutablePointer<UInt8>?,
        UnsafePointer<UInt8>?,
        UnsafePointer<UInt8>?,
        UnsafeMutableRawPointer?
    ) -> Int32 = { output, x32, _, _ in
        guard let output, let x32 else { return 0 }
        output.update(from: x32, count: 32)
        return 1
    }

    private static let ecdhCompressedPointHash: @convention(c) (
        UnsafeMutablePointer<UInt8>?,
        UnsafePointer<UInt8>?,
        UnsafePointer<UInt8>?,
        UnsafeMutableRawPointer?
    ) -> Int32 = { output, x32, y32, _ in
        guard let output, let x32, let y32 else { return 0 }
        output[0] = (y32[31] & 0x01) | 0x02
        output.advanced(by: 1).update(from: x32, count: 32)
        return 1
    }

    private static func fillRandomBytes(_ bytes: inout [UInt8]) -> Bool {
        #if canImport(Security)
        return SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess
        #else
        var generator = SystemRandomNumberGenerator()
        for idx in bytes.indices {
            bytes[idx] = UInt8.random(in: 0...UInt8.max, using: &generator)
        }
        return true
        #endif
    }

    private static func constantTimeEqual(
        _ lhs: UnsafeMutableBufferPointer<UInt8>,
        _ rhs: UnsafeMutableBufferPointer<UInt8>
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for index in 0..<lhs.count {
            diff |= lhs[index] ^ rhs[index]
        }
        return diff == 0
    }

    private static func wipeRaw(_ base: UnsafeMutableRawPointer?, count: Int) {
        guard let base, count > 0 else { return }
        #if canImport(Darwin)
        _ = memset_s(base, count, 0, count)
        #elseif canImport(Glibc)
        explicit_bzero(base, count)
        #else
        base.initializeMemory(as: UInt8.self, repeating: 0, count: count)
        #endif
    }

    private static func wipe(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBytes { ptr in
            wipeRaw(ptr.baseAddress, count: ptr.count)
        }
    }

    private static func wipeValue<T>(_ value: inout T) {
        withUnsafeMutableBytes(of: &value) { ptr in
            wipeRaw(ptr.baseAddress, count: ptr.count)
        }
    }
}
