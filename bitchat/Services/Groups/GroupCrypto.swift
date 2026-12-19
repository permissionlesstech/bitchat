//
// GroupCrypto.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitSecp256k1
import CryptoKit
import Foundation
import os
import Security

// MARK: - Crypto

enum GroupCryptoError: Error, Equatable {
    case malformedPayload
    case signingFailed
    case sealFailed
    case decryptionFailed
    case badSenderSignature
}

enum GroupCrypto {
    static let messageSigningDomain = Data("bitchat-group-msg-v1".utf8)
    static let nostrBindingDomain = Data("bitchat-group-nostr-bind-v1".utf8)
    static let crewTelemetryDomain = Data("bitchat-crew-v1".utf8)

    /// Bidirectional cryptographic proof binding a group member's pinned Ed25519
    /// `senderSigningKey` to their x-only Nostr public key:
    /// - `ed25519Signature` (by `senderSigningKey`): stops any other group member
    ///   who knows the shared epoch key from tampering with or injecting a route
    ///   into a decrypted message.
    /// - `schnorrSignature` (by `nostrPubkey`): stops a malicious member from
    ///   claiming another user's Nostr public key under their own signing key.
    struct SignedNostrBinding: Equatable, Hashable, Sendable {
        let nostrPubkey: Data
        let ed25519Signature: Data
        let schnorrSignature: Data

        var nostrPubkeyHex: String {
            nostrPubkey.hexEncodedString().lowercased()
        }
    }

    /// Bounded memoization cache for complete, already-verified `(senderSigningKey,
    /// SignedNostrBinding)` proofs. Keying on all 192 proof bytes makes a cache hit
    /// cryptographically equivalent to re-verifying Ed25519 + BIP-340 Schnorr while
    /// avoiding repeated elliptic-curve verifications for repeat group senders.
    private struct VerifiedBindingKey: Hashable, Sendable {
        let senderSigningKey: Data
        let binding: SignedNostrBinding

        static func == (lhs: VerifiedBindingKey, rhs: VerifiedBindingKey) -> Bool {
            lhs.senderSigningKey == rhs.senderSigningKey && lhs.binding == rhs.binding
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(senderSigningKey)
            hasher.combine(binding)
        }
    }

    private struct VerifiedBindingCacheState {
        var keys: Set<VerifiedBindingKey> = []
        var order: [VerifiedBindingKey] = []
        var head = 0
    }

    private static let maxCachedVerifiedBindings = 256
    private static let verifiedBindingCache = OSAllocatedUnfairLock(initialState: VerifiedBindingCacheState())

    static func clearVerifiedBindingCacheForPanic() {
        verifiedBindingCache.withLock { state in
            state.keys.removeAll(keepingCapacity: false)
            state.order.removeAll(keepingCapacity: false)
            state.head = 0
        }
    }

    private enum InnerField: UInt8 {
        case messageID = 0x01
        case senderSigningKey = 0x02
        case senderNickname = 0x03
        case timestamp = 0x04
        case content = 0x05
        case signature = 0x06
        /// Optional 32-byte raw x-only Nostr public key (ignored by legacy clients).
        /// Accepted on open only when paired with valid `0x08` + `0x09` proofs.
        case senderNostrPubkey = 0x07
        /// 64-byte Ed25519 signature by `senderSigningKey` over `nostrBindingContent`.
        case senderNostrSigningSig = 0x08
        /// 64-byte BIP-340 Schnorr signature by `senderNostrPubkey` over `SHA256(nostrBindingContent)`.
        case senderNostrSchnorrSig = 0x09
        /// Optional 15-byte encrypted Crew Radar location beacon (signed by `0x0C`).
        case crewLocation = 0x0A
        /// Optional 2-byte structured Crew Check-In payload (signed by `0x0C`).
        case crewCheckIn = 0x0B
        /// 64-byte Ed25519 signature by `senderSigningKey` binding `0x0A` / `0x0B` to this message.
        case crewTelemetrySig = 0x0C
        /// 64-byte Ed25519 signature over `messageSigningContentV2` binding
        /// `senderNickname` and length-prefixed fields. Required on receive since
        /// #2677: `openMessage` refuses a message without it. Builds up to v2.1.0
        /// send only the V1 signature (`0x06`), so their messages are refused.
        /// `0x06` is still sent, so those builds can read ours.
        case signatureV2 = 0x0D
    }

    static func crewTelemetrySigningContent(
        groupID: Data,
        epoch: UInt32,
        messageID: String,
        timestampMs: UInt64,
        locationBytes: Data?,
        checkInBytes: Data?
    ) -> Data? {
        guard let locLen = UInt8(exactly: locationBytes?.count ?? 0),
              let checkLen = UInt8(exactly: checkInBytes?.count ?? 0) else {
            return nil
        }
        var data = crewTelemetryDomain
        data.append(groupID)
        data.append(GroupTLV.epochData(epoch))
        data.append(Data(messageID.utf8))
        data.append(GroupTLV.timestampData(timestampMs))
        data.append(locLen)
        if let locationBytes { data.append(locationBytes) }
        data.append(checkLen)
        if let checkInBytes { data.append(checkInBytes) }
        return data
    }

    /// Domain-separated preimage proving a bidirectional binding between a
    /// member's Ed25519 group signing key and their x-only Nostr public key.
    static func nostrBindingContent(senderSigningKey: Data, nostrPubkey: Data) -> Data {
        var data = nostrBindingDomain
        data.append(senderSigningKey)
        data.append(nostrPubkey)
        return data
    }

    /// Creates a bidirectional Ed25519 + BIP-340 Schnorr binding proof for
    /// embedding in sealed group messages.
    static func makeSignedNostrBinding(
        senderSigningKey: Data,
        nostrIdentity: NostrIdentity,
        signWithEd25519: (Data) -> Data?
    ) -> SignedNostrBinding? {
        guard senderSigningKey.count == 32,
              let nostrPubkey = Data(hexString: nostrIdentity.publicKeyHex),
              nostrPubkey.count == 32,
              let schnorrKey = try? nostrIdentity.schnorrSigningKey() else {
            return nil
        }
        let bindingContent = nostrBindingContent(
            senderSigningKey: senderSigningKey,
            nostrPubkey: nostrPubkey
        )
        guard let ed25519Sig = signWithEd25519(bindingContent), ed25519Sig.count == 64 else {
            return nil
        }
        var auxRand = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, auxRand.count, &auxRand) == errSecSuccess else {
            return nil
        }
        let digest = Data(SHA256.hash(data: bindingContent))
        guard let schnorrSig = try? schnorrKey.sign(message: Array(digest), auxiliaryRand: auxRand),
              schnorrSig.count == 64 else {
            return nil
        }
        return SignedNostrBinding(
            nostrPubkey: nostrPubkey,
            ed25519Signature: ed25519Sig,
            schnorrSignature: schnorrSig
        )
    }

    /// Verifies both directions of a group sender's Nostr binding proof.
    static func verifySignedNostrBinding(
        _ binding: SignedNostrBinding,
        senderSigningKey: Data
    ) -> Bool {
        guard senderSigningKey.count == 32,
              binding.nostrPubkey.count == 32,
              binding.ed25519Signature.count == 64,
              binding.schnorrSignature.count == 64 else {
            return false
        }
        let cacheKey = VerifiedBindingKey(senderSigningKey: senderSigningKey, binding: binding)
        if verifiedBindingCache.withLock({ $0.keys.contains(cacheKey) }) {
            return true
        }
        let bindingContent = nostrBindingContent(
            senderSigningKey: senderSigningKey,
            nostrPubkey: binding.nostrPubkey
        )
        guard verify(signature: binding.ed25519Signature, for: bindingContent, publicKey: senderSigningKey) else {
            return false
        }
        let digest = Data(SHA256.hash(data: bindingContent))
        let valid = BitSecp256k1.verifySchnorr(
            signature: binding.schnorrSignature,
            message: Array(digest),
            xonlyPublicKey: binding.nostrPubkey
        )
        if valid {
            verifiedBindingCache.withLock { state in
                guard state.keys.insert(cacheKey).inserted else { return }
                state.order.append(cacheKey)
                while state.keys.count > Self.maxCachedVerifiedBindings,
                      state.head < state.order.count {
                    let evicted = state.order[state.head]
                    state.head += 1
                    state.keys.remove(evicted)
                }
                if state.head >= 64 && state.head * 2 >= state.order.count {
                    state.order.removeFirst(state.head)
                    state.head = 0
                }
            }
        }
        return valid
    }

    /// Legacy v1 message signing bytes (retained for backward-compatible verification).
    static func messageSigningContent(groupID: Data, epoch: UInt32, messageID: String, timestampMs: UInt64, content: String) -> Data {
        var data = messageSigningDomain
        data.append(groupID)
        data.append(GroupTLV.epochData(epoch))
        data.append(Data(messageID.utf8))
        data.append(GroupTLV.timestampData(timestampMs))
        data.append(Data(content.utf8))
        return data
    }

    private static let messageSigningDomainV2 = Data("bitchat-group-msg-v2".utf8)

    /// Hardened v2 message signing bytes: length-prefixes all variable-length fields
    /// and binds `senderNickname` so another member with the shared epoch key cannot
    /// spoof a sender's display name or shift field boundaries.
    static func messageSigningContentV2(
        groupID: Data,
        epoch: UInt32,
        messageID: String,
        senderNickname: String,
        timestampMs: UInt64,
        content: String
    ) -> Data {
        func appendLengthPrefixed(_ bytes: Data, into out: inout Data) {
            var len = UInt32(bytes.count).bigEndian
            withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
            out.append(bytes)
        }
        var data = messageSigningDomainV2
        data.append(groupID)
        data.append(GroupTLV.epochData(epoch))
        appendLengthPrefixed(Data(messageID.utf8), into: &data)
        appendLengthPrefixed(Data(senderNickname.utf8), into: &data)
        data.append(GroupTLV.timestampData(timestampMs))
        appendLengthPrefixed(Data(content.utf8), into: &data)
        return data
    }

    static func verify(signature: Data, for data: Data, publicKey: Data) -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else { return false }
        return key.isValidSignature(signature, for: data)
    }

    /// Seals a group message: builds the signed inner TLV and encrypts it with
    /// the epoch key. The cleartext group ID and epoch are bound into the AEAD
    /// as additional data so ciphertext cannot be replayed across groups or
    /// epochs. Returns the encoded 0x25 packet payload.
    static func sealMessage(
        content: String,
        messageID: String,
        senderNickname: String,
        senderSigningKey: Data,
        senderNostrBinding: SignedNostrBinding? = nil,
        crewLocation: CrewLocationBeacon? = nil,
        crewCheckIn: CrewCheckInPayload? = nil,
        timestampMs: UInt64,
        groupID: Data,
        epoch: UInt32,
        key: Data,
        sign: (Data) -> Data?
    ) throws -> Data {
        guard !messageID.isEmpty,
              !messageID.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }) else {
            throw GroupCryptoError.malformedPayload
        }
        let legacySigningContent = messageSigningContent(
            groupID: groupID,
            epoch: epoch,
            messageID: messageID,
            timestampMs: timestampMs,
            content: content
        )
        let v2SigningContent = messageSigningContentV2(
            groupID: groupID,
            epoch: epoch,
            messageID: messageID,
            senderNickname: senderNickname,
            timestampMs: timestampMs,
            content: content
        )
        guard let signature = sign(legacySigningContent), signature.count == 64,
              let signatureV2 = sign(v2SigningContent), signatureV2.count == 64 else {
            throw GroupCryptoError.signingFailed
        }

        var inner = Data()
        try GroupTLV.put(InnerField.messageID.rawValue, Data(messageID.utf8), into: &inner)
        try GroupTLV.put(InnerField.senderSigningKey.rawValue, senderSigningKey, into: &inner)
        try GroupTLV.put(InnerField.senderNickname.rawValue, Data(senderNickname.utf8), into: &inner)
        try GroupTLV.put(InnerField.timestamp.rawValue, GroupTLV.timestampData(timestampMs), into: &inner)
        try GroupTLV.put(InnerField.content.rawValue, Data(content.utf8), into: &inner)
        try GroupTLV.put(InnerField.signature.rawValue, signature, into: &inner)
        try GroupTLV.put(InnerField.signatureV2.rawValue, signatureV2, into: &inner)
        if let binding = senderNostrBinding,
           binding.nostrPubkey.count == 32,
           binding.ed25519Signature.count == 64,
           binding.schnorrSignature.count == 64 {
            try GroupTLV.put(InnerField.senderNostrPubkey.rawValue, binding.nostrPubkey, into: &inner)
            try GroupTLV.put(InnerField.senderNostrSigningSig.rawValue, binding.ed25519Signature, into: &inner)
            try GroupTLV.put(InnerField.senderNostrSchnorrSig.rawValue, binding.schnorrSignature, into: &inner)
        }
        if crewLocation != nil || crewCheckIn != nil {
            let locBytes = crewLocation?.encode()
            let checkBytes = crewCheckIn?.encode()
            guard let telemetryContent = crewTelemetrySigningContent(
                groupID: groupID,
                epoch: epoch,
                messageID: messageID,
                timestampMs: timestampMs,
                locationBytes: locBytes,
                checkInBytes: checkBytes
            ), let telemetrySig = sign(telemetryContent), telemetrySig.count == 64 else {
                throw GroupCryptoError.signingFailed
            }
            if let locBytes {
                try GroupTLV.put(InnerField.crewLocation.rawValue, locBytes, into: &inner)
            }
            if let checkBytes {
                try GroupTLV.put(InnerField.crewCheckIn.rawValue, checkBytes, into: &inner)
            }
            try GroupTLV.put(InnerField.crewTelemetrySig.rawValue, telemetrySig, into: &inner)
        }

        do {
            let symmetricKey = SymmetricKey(data: key)
            var aad = groupID
            aad.append(GroupTLV.epochData(epoch))
            let sealed = try ChaChaPoly.seal(inner, using: symmetricKey, authenticating: aad)
            var ciphertext = sealed.ciphertext
            ciphertext.append(sealed.tag)
            let isSilentTelemetry = content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && crewLocation != nil
                && crewCheckIn == nil
            let envelope = GroupMessageEnvelope(
                groupID: groupID,
                epoch: epoch,
                nonce: Data(sealed.nonce),
                ciphertext: ciphertext,
                isSilentTelemetry: isSilentTelemetry
            )
            return try envelope.encode()
        } catch {
            throw GroupCryptoError.sealFailed
        }
    }

    /// Opens a group message envelope with the epoch key: decrypts, parses the
    /// inner TLV, and verifies the sender's Ed25519 signature. Roster
    /// membership of the sender is the CALLER's check — this function only
    /// proves the payload was authored by `senderSigningKey`.
    static func openMessage(_ envelope: GroupMessageEnvelope, key: Data) throws -> GroupMessagePlaintext {
        let inner: Data
        do {
            let symmetricKey = SymmetricKey(data: key)
            var aad = envelope.groupID
            aad.append(GroupTLV.epochData(envelope.epoch))
            let nonce = try ChaChaPoly.Nonce(data: envelope.nonce)
            guard envelope.ciphertext.count > 16 else { throw GroupCryptoError.decryptionFailed }
            let tag = envelope.ciphertext.suffix(16)
            let body = envelope.ciphertext.prefix(envelope.ciphertext.count - 16)
            let sealedBox = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: body, tag: tag)
            inner = try ChaChaPoly.open(sealedBox, using: symmetricKey, authenticating: aad)
        } catch {
            throw GroupCryptoError.decryptionFailed
        }

        guard let fields = GroupTLV.parse(inner) else { throw GroupCryptoError.malformedPayload }
        var messageID: String?
        var senderSigningKey: Data?
        var senderNickname: String?
        var timestampMs: UInt64?
        var content: String?
        var signature: Data?
        var signatureV2: Data?
        var senderNostrPubkeyBytes: Data?
        var senderNostrSigningSig: Data?
        var senderNostrSchnorrSig: Data?
        var rawCrewLocation: Data?
        var rawCrewCheckIn: Data?
        var crewTelemetrySig: Data?
        for (type, value) in fields {
            switch InnerField(rawValue: type) {
            case .messageID:
                messageID = String(data: value, encoding: .utf8)
            case .senderSigningKey where value.count == 32:
                senderSigningKey = value
            case .senderNickname:
                senderNickname = String(data: value, encoding: .utf8)
            case .timestamp:
                timestampMs = GroupTLV.timestamp(from: value)
            case .content:
                content = String(data: value, encoding: .utf8)
            case .signature where value.count == 64:
                signature = value
            case .signatureV2 where value.count == 64:
                signatureV2 = value
            case .senderNostrPubkey where value.count == 32:
                senderNostrPubkeyBytes = value
            case .senderNostrSigningSig where value.count == 64:
                senderNostrSigningSig = value
            case .senderNostrSchnorrSig where value.count == 64:
                senderNostrSchnorrSig = value
            case .crewLocation where value.count == CrewLocationBeacon.wireByteCount:
                rawCrewLocation = value
            case .crewCheckIn where value.count == CrewCheckInPayload.wireByteCount:
                rawCrewCheckIn = value
            case .crewTelemetrySig where value.count == 64:
                crewTelemetrySig = value
            default:
                break
            }
        }
        guard let messageID, !messageID.isEmpty,
              !messageID.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }),
              let senderSigningKey,
              let senderNickname,
              let timestampMs,
              let content,
              let signature,
              let signatureV2 else { throw GroupCryptoError.malformedPayload }

        let signingContentV1 = messageSigningContent(
            groupID: envelope.groupID,
            epoch: envelope.epoch,
            messageID: messageID,
            timestampMs: timestampMs,
            content: content
        )
        guard verify(signature: signature, for: signingContentV1, publicKey: senderSigningKey) else {
            throw GroupCryptoError.badSenderSignature
        }
        let signingContentV2 = messageSigningContentV2(
            groupID: envelope.groupID,
            epoch: envelope.epoch,
            messageID: messageID,
            senderNickname: senderNickname,
            timestampMs: timestampMs,
            content: content
        )
        guard verify(signature: signatureV2, for: signingContentV2, publicKey: senderSigningKey) else {
            throw GroupCryptoError.badSenderSignature
        }

        // Verify sender's Ed25519 telemetry signature before trusting location or check-in pins.
        var verifiedLocation: CrewLocationBeacon?
        var verifiedCheckIn: CrewCheckInPayload?
        if let telemetrySig = crewTelemetrySig,
           (rawCrewLocation != nil || rawCrewCheckIn != nil),
           let telemetryContent = crewTelemetrySigningContent(
               groupID: envelope.groupID,
               epoch: envelope.epoch,
               messageID: messageID,
               timestampMs: timestampMs,
               locationBytes: rawCrewLocation,
               checkInBytes: rawCrewCheckIn
           ) {
            if verify(signature: telemetrySig, for: telemetryContent, publicKey: senderSigningKey) {
                verifiedLocation = rawCrewLocation.flatMap(CrewLocationBeacon.decode)
                verifiedCheckIn = rawCrewCheckIn.flatMap(CrewCheckInPayload.decode)
            }
        }

        // Only expose a learned Nostr route when backed by a valid bidirectional
        // Ed25519 + BIP-340 Schnorr proof so another group member who knows the
        // epoch key cannot inject or substitute a Nostr pubkey.
        let verifiedNostrPubkeyHex: String?
        if let nostrBytes = senderNostrPubkeyBytes,
           let edSig = senderNostrSigningSig,
           let schnorrSig = senderNostrSchnorrSig {
            let binding = SignedNostrBinding(
                nostrPubkey: nostrBytes,
                ed25519Signature: edSig,
                schnorrSignature: schnorrSig
            )
            verifiedNostrPubkeyHex = verifySignedNostrBinding(binding, senderSigningKey: senderSigningKey)
                ? binding.nostrPubkeyHex
                : nil
        } else {
            verifiedNostrPubkeyHex = nil
        }

        return GroupMessagePlaintext(
            messageID: messageID,
            senderSigningKey: senderSigningKey,
            senderNickname: senderNickname,
            timestampMs: timestampMs,
            content: content,
            senderNostrPubkeyHex: verifiedNostrPubkeyHex,
            crewLocation: verifiedLocation,
            crewCheckIn: verifiedCheckIn
        )
    }
}
