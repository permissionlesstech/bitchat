//
// GroupProtocolTests.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CryptoKit
import Foundation
import Testing
import BitFoundation
@testable import bitchat

struct GroupProtocolTests {

    // MARK: - Fixtures

    /// Deterministic member identity: an Ed25519 keypair plus the 64-hex
    /// fingerprint the roster pins.
    private struct TestIdentity {
        let signingKey: Curve25519.Signing.PrivateKey
        let fingerprint: String

        init(seed: UInt8) {
            signingKey = Curve25519.Signing.PrivateKey()
            fingerprint = Data(repeating: seed, count: 32).hexEncodedString()
        }

        var member: GroupMember {
            GroupMember(
                fingerprint: fingerprint,
                signingKey: signingKey.publicKey.rawRepresentation,
                nickname: "peer-\(fingerprint.prefix(4))"
            )
        }

        func sign(_ data: Data) -> Data? {
            try? signingKey.signature(for: data)
        }
    }

    private let creator = TestIdentity(seed: 0xC1)
    private let member = TestIdentity(seed: 0xA2)
    private let outsider = TestIdentity(seed: 0xE3)

    private let groupID = Data((0..<16).map { UInt8($0) })
    private let key = Data(repeating: 0x42, count: 32)

    private func makeGroup(extraMembers: [GroupMember] = [], epoch: UInt32 = 1) -> BitchatGroup {
        BitchatGroup(
            groupID: groupID,
            name: "trail crew",
            epoch: epoch,
            members: [creator.member, member.member] + extraMembers,
            creatorFingerprint: creator.fingerprint
        )
    }

    // MARK: - State payload (invite / key update)

    @Test func statePayloadRoundTripAndSignatureVerify() throws {
        let group = makeGroup()
        let payload = try #require(GroupStatePayload.makeSigned(group: group, key: key, sign: creator.sign))
        let encoded = try #require(payload.encode())

        let decoded = try #require(GroupStatePayload.decode(encoded))
        #expect(decoded == payload)
        #expect(decoded.groupID == groupID)
        #expect(decoded.name == "trail crew")
        #expect(decoded.key == key)
        #expect(decoded.epoch == 1)
        #expect(decoded.members == group.members)
        #expect(decoded.creatorFingerprint == creator.fingerprint)
        #expect(decoded.verifyCreatorSignature())
        #expect(decoded.asGroup == group)
    }

    @Test func forgedCreatorSignatureIsRejected() throws {
        let group = makeGroup()
        // Signed by a member who is in the roster but is NOT the creator.
        let forged = try #require(GroupStatePayload.makeSigned(group: group, key: key, sign: member.sign))
        #expect(!forged.verifyCreatorSignature())

        // An outsider signing is equally rejected.
        let outsiderForged = try #require(GroupStatePayload.makeSigned(group: group, key: key, sign: outsider.sign))
        #expect(!outsiderForged.verifyCreatorSignature())
    }

    @Test func tamperedStateFailsSignature() throws {
        let group = makeGroup()
        let payload = try #require(GroupStatePayload.makeSigned(group: group, key: key, sign: creator.sign))

        // Bumping the epoch invalidates the signature.
        let epochTampered = GroupStatePayload(
            groupID: payload.groupID,
            name: payload.name,
            key: payload.key,
            epoch: payload.epoch + 1,
            members: payload.members,
            creatorFingerprint: payload.creatorFingerprint,
            signature: payload.signature
        )
        #expect(!epochTampered.verifyCreatorSignature())

        // So does swapping the key.
        let keyTampered = GroupStatePayload(
            groupID: payload.groupID,
            name: payload.name,
            key: Data(repeating: 0x99, count: 32),
            epoch: payload.epoch,
            members: payload.members,
            creatorFingerprint: payload.creatorFingerprint,
            signature: payload.signature
        )
        #expect(!keyTampered.verifyCreatorSignature())

        // And so does adding a member to the roster.
        let rosterTampered = GroupStatePayload(
            groupID: payload.groupID,
            name: payload.name,
            key: payload.key,
            epoch: payload.epoch,
            members: payload.members + [outsider.member],
            creatorFingerprint: payload.creatorFingerprint,
            signature: payload.signature
        )
        #expect(!rosterTampered.verifyCreatorSignature())
    }

    @Test func creatorMissingFromRosterIsRejected() throws {
        // State claiming a creator whose fingerprint is not in the roster has
        // no key to verify against and must fail closed.
        let group = BitchatGroup(
            groupID: groupID,
            name: "orphan",
            epoch: 1,
            members: [member.member],
            creatorFingerprint: creator.fingerprint
        )
        guard let rosterBlob = GroupRosterCoding.encode(group.members) else {
            Issue.record("roster should encode")
            return
        }
        let content = GroupStatePayload.signingContent(groupID: groupID, epoch: 1, key: key, rosterBlob: rosterBlob, name: group.name)
        let payload = GroupStatePayload(
            groupID: groupID,
            name: group.name,
            key: key,
            epoch: 1,
            members: group.members,
            creatorFingerprint: creator.fingerprint,
            signature: creator.sign(content) ?? Data()
        )
        #expect(!payload.verifyCreatorSignature())
    }

    @Test func rosterCapIsEnforcedOnTheWire() {
        let cap = BitchatGroup.maxMembers
        // cap + 1 members cannot be encoded…
        let overCap = (0..<(cap + 1)).map { TestIdentity(seed: UInt8($0 + 1)).member }
        #expect(GroupRosterCoding.encode(overCap) == nil)

        // …and a hand-built blob claiming cap + 1 members fails to decode.
        let atCap = (0..<cap).map { TestIdentity(seed: UInt8($0 + 1)).member }
        guard var blob = GroupRosterCoding.encode(atCap) else {
            Issue.record("Max-cap roster should encode")
            return
        }
        #expect(GroupRosterCoding.decode(blob)?.count == cap)
        blob[blob.startIndex] = UInt8(cap + 1)
        #expect(GroupRosterCoding.decode(blob) == nil)
    }

    // MARK: - Message seal / open

    @Test func messageRoundTrip() throws {
        let group = makeGroup()
        let timestampMs: UInt64 = 1_750_000_000_000
        let sealed = try GroupCrypto.sealMessage(
            content: "summit at noon",
            messageID: "msg-1",
            senderNickname: "alice",
            senderSigningKey: member.member.signingKey,
            timestampMs: timestampMs,
            groupID: groupID,
            epoch: group.epoch,
            key: key,
            sign: member.sign
        )

        let envelope = try #require(GroupMessageEnvelope.decode(sealed))
        #expect(envelope.groupID == groupID)
        #expect(envelope.epoch == group.epoch)

        let plaintext = try GroupCrypto.openMessage(envelope, key: key)
        #expect(plaintext.messageID == "msg-1")
        #expect(plaintext.content == "summit at noon")
        #expect(plaintext.senderNickname == "alice")
        #expect(plaintext.timestampMs == timestampMs)
        #expect(plaintext.senderSigningKey == member.member.signingKey)

        // The roster resolves the sender; an outsider's key would not.
        #expect(group.member(withSigningKey: plaintext.senderSigningKey) != nil)
        #expect(group.member(withSigningKey: outsider.member.signingKey) == nil)
    }

    @Test func wrongKeyFailsToDecrypt() throws {
        let sealed = try GroupCrypto.sealMessage(
            content: "hi",
            messageID: "msg-2",
            senderNickname: "alice",
            senderSigningKey: member.member.signingKey,
            timestampMs: 1,
            groupID: groupID,
            epoch: 1,
            key: key,
            sign: member.sign
        )
        let envelope = try #require(GroupMessageEnvelope.decode(sealed))
        #expect(throws: GroupCryptoError.decryptionFailed) {
            _ = try GroupCrypto.openMessage(envelope, key: Data(repeating: 0x7F, count: 32))
        }
    }

    @Test func epochIsBoundIntoTheCiphertext() throws {
        // Re-labeling an epoch-1 envelope as epoch 2 must break the AEAD:
        // a rotated-out member cannot replay old ciphertext into a new epoch.
        let sealed = try GroupCrypto.sealMessage(
            content: "hi",
            messageID: "msg-3",
            senderNickname: "alice",
            senderSigningKey: member.member.signingKey,
            timestampMs: 1,
            groupID: groupID,
            epoch: 1,
            key: key,
            sign: member.sign
        )
        let envelope = try #require(GroupMessageEnvelope.decode(sealed))
        let relabeled = GroupMessageEnvelope(
            groupID: envelope.groupID,
            epoch: 2,
            nonce: envelope.nonce,
            ciphertext: envelope.ciphertext
        )
        #expect(throws: GroupCryptoError.decryptionFailed) {
            _ = try GroupCrypto.openMessage(relabeled, key: key)
        }
    }

    @Test func badSenderSignatureIsRejected() throws {
        // A key-holder who signs with a key other than the one they claim
        // (or garbage) is dropped even though decryption succeeds.
        let sealed = try GroupCrypto.sealMessage(
            content: "spoof",
            messageID: "msg-4",
            senderNickname: "mallory",
            senderSigningKey: member.member.signingKey, // claims member's key…
            timestampMs: 1,
            groupID: groupID,
            epoch: 1,
            key: key,
            sign: outsider.sign // …but signs with the outsider's
        )
        let envelope = try #require(GroupMessageEnvelope.decode(sealed))
        #expect(throws: GroupCryptoError.badSenderSignature) {
            _ = try GroupCrypto.openMessage(envelope, key: key)
        }
    }

    @Test func tamperedCiphertextFailsToOpen() throws {
        let sealed = try GroupCrypto.sealMessage(
            content: "hi",
            messageID: "msg-5",
            senderNickname: "alice",
            senderSigningKey: member.member.signingKey,
            timestampMs: 1,
            groupID: groupID,
            epoch: 1,
            key: key,
            sign: member.sign
        )
        let envelope = try #require(GroupMessageEnvelope.decode(sealed))
        var flipped = envelope.ciphertext
        flipped[flipped.startIndex] ^= 0x01
        let tampered = GroupMessageEnvelope(
            groupID: envelope.groupID,
            epoch: envelope.epoch,
            nonce: envelope.nonce,
            ciphertext: flipped
        )
        #expect(throws: GroupCryptoError.decryptionFailed) {
            _ = try GroupCrypto.openMessage(tampered, key: key)
        }
    }

    @Test func malformedEnvelopesAreRejected() {
        #expect(GroupMessageEnvelope.decode(Data()) == nil)
        #expect(GroupMessageEnvelope.decode(Data([0x01, 0x00])) == nil)
        #expect(GroupStatePayload.decode(Data([0xFF, 0x00, 0x01])) == nil)
    }

    // MARK: - Oversize / UTF-8 safety (Codex findings)

    @Test func oversizeMessageContentFailsToSealInsteadOfTruncating() {
        // A content whose UTF-8 exceeds the 16-bit TLV length must fail to
        // seal (surfacing send_failed) rather than silently truncate into a
        // ciphertext recipients would drop.
        let oversize = String(repeating: "a", count: 70_000)
        #expect(throws: (any Error).self) {
            _ = try GroupCrypto.sealMessage(
                content: oversize,
                messageID: "big",
                senderNickname: "alice",
                senderSigningKey: member.member.signingKey,
                timestampMs: 1,
                groupID: groupID,
                epoch: 1,
                key: key,
                sign: member.sign
            )
        }
    }

    @Test func multiByteNicknameTruncatesOnScalarBoundary() throws {
        // 40 euro signs = 120 UTF-8 bytes; a raw 64-byte prefix would split
        // the 21st scalar and make the roster undecodable. Truncation must
        // land on a Character boundary so the blob round-trips.
        let euros = String(repeating: "€", count: 40)
        let wide = GroupMember(
            fingerprint: creator.fingerprint,
            signingKey: creator.member.signingKey,
            nickname: euros
        )
        let blob = try #require(GroupRosterCoding.encode([wide]))
        let decoded = try #require(GroupRosterCoding.decode(blob))
        #expect(decoded.count == 1)
        #expect(Data(decoded[0].nickname.utf8).count <= 64)
        #expect(decoded[0].nickname.allSatisfy { $0 == "€" })
        #expect(!decoded[0].nickname.isEmpty)
    }

    // MARK: - Signable-bytes forward-proofing

    @Test func creatorSignatureCoversName() throws {
        let group = makeGroup()
        let payload = try #require(GroupStatePayload.makeSigned(group: group, key: key, sign: creator.sign))
        #expect(payload.verifyCreatorSignature())

        // Swapping only the display name must invalidate the creator signature.
        let renamed = GroupStatePayload(
            groupID: payload.groupID,
            name: "totally different name",
            key: payload.key,
            epoch: payload.epoch,
            members: payload.members,
            creatorFingerprint: payload.creatorFingerprint,
            signature: payload.signature
        )
        #expect(!renamed.verifyCreatorSignature())
    }

    @Test func messageSignatureCoversEpoch() {
        // The signed bytes differ by epoch, so a signature captured at one
        // epoch cannot verify when re-sealed under a later epoch key.
        let atEpoch1 = GroupCrypto.messageSigningContent(
            groupID: groupID, epoch: 1, messageID: "m", timestampMs: 1, content: "x"
        )
        let atEpoch2 = GroupCrypto.messageSigningContent(
            groupID: groupID, epoch: 2, messageID: "m", timestampMs: 1, content: "x"
        )
        #expect(atEpoch1 != atEpoch2)
    }

    @Test func sealedMessageRoundTripsSignedSenderNostrBindingAndRejectsTampering() throws {
        let aliceNostr = try NostrIdentity.generate()
        let eveNostr = try NostrIdentity.generate()
        let validBinding = try #require(GroupCrypto.makeSignedNostrBinding(
            senderSigningKey: creator.member.signingKey,
            nostrIdentity: aliceNostr,
            signWithEd25519: creator.sign
        ))

        let payloadWithNostr = try GroupCrypto.sealMessage(
            content: "hello hybrid",
            messageID: "msg-nostr-1",
            senderNickname: "alice",
            senderSigningKey: creator.member.signingKey,
            senderNostrBinding: validBinding,
            timestampMs: 1_700_000_000_000,
            groupID: groupID,
            epoch: 1,
            key: key,
            sign: creator.sign
        )
        let envelopeWithNostr = try #require(GroupMessageEnvelope.decode(payloadWithNostr))
        let openedWithNostr = try GroupCrypto.openMessage(envelopeWithNostr, key: key)
        #expect(openedWithNostr.content == "hello hybrid")
        #expect(openedWithNostr.senderNostrPubkeyHex == aliceNostr.publicKeyHex.lowercased())

        // Attack 1 (Codex P1): Eve has the epoch key and splices her own valid
        // signed binding onto Alice's message -> Ed25519 binding fails against
        // Alice's senderSigningKey, so senderNostrPubkeyHex MUST be nil.
        let eveBinding = try #require(GroupCrypto.makeSignedNostrBinding(
            senderSigningKey: member.member.signingKey,
            nostrIdentity: eveNostr,
            signWithEd25519: member.sign
        ))
        let splicedPayload = try GroupCrypto.sealMessage(
            content: "hello hybrid",
            messageID: "msg-nostr-spliced",
            senderNickname: "alice",
            senderSigningKey: creator.member.signingKey,
            senderNostrBinding: eveBinding,
            timestampMs: 1_700_000_000_000,
            groupID: groupID,
            epoch: 1,
            key: key,
            sign: creator.sign
        )
        let splicedEnvelope = try #require(GroupMessageEnvelope.decode(splicedPayload))
        let openedSpliced = try GroupCrypto.openMessage(splicedEnvelope, key: key)
        #expect(openedSpliced.content == "hello hybrid")
        #expect(openedSpliced.senderNostrPubkeyHex == nil)

        // Attack 2: Eve signs Ed25519 claiming Alice's Nostr pubkey without
        // Alice's Schnorr proof -> Schnorr verification fails -> nil.
        let aliceNostrBytes = try #require(Data(hexString: aliceNostr.publicKeyHex))
        let forgedEd25519Sig = try #require(member.sign(
            GroupCrypto.nostrBindingContent(
                senderSigningKey: member.member.signingKey,
                nostrPubkey: aliceNostrBytes
            )
        ))
        let forgedBinding = GroupCrypto.SignedNostrBinding(
            nostrPubkey: aliceNostrBytes,
            ed25519Signature: forgedEd25519Sig,
            schnorrSignature: eveBinding.schnorrSignature
        )
        let forgedPayload = try GroupCrypto.sealMessage(
            content: "claiming victim nostr",
            messageID: "msg-nostr-forged",
            senderNickname: "eve",
            senderSigningKey: member.member.signingKey,
            senderNostrBinding: forgedBinding,
            timestampMs: 1_700_000_000_002,
            groupID: groupID,
            epoch: 1,
            key: key,
            sign: member.sign
        )
        let forgedEnvelope = try #require(GroupMessageEnvelope.decode(forgedPayload))
        let openedForged = try GroupCrypto.openMessage(forgedEnvelope, key: key)
        #expect(openedForged.content == "claiming victim nostr")
        #expect(openedForged.senderNostrPubkeyHex == nil)

        // Legacy messages without senderNostrBinding still open cleanly with nil.
        let payloadLegacy = try GroupCrypto.sealMessage(
            content: "hello legacy",
            messageID: "msg-legacy-1",
            senderNickname: "alice",
            senderSigningKey: creator.member.signingKey,
            timestampMs: 1_700_000_000_001,
            groupID: groupID,
            epoch: 1,
            key: key,
            sign: creator.sign
        )
        let envelopeLegacy = try #require(GroupMessageEnvelope.decode(payloadLegacy))
        let openedLegacy = try GroupCrypto.openMessage(envelopeLegacy, key: key)
        #expect(openedLegacy.content == "hello legacy")
        #expect(openedLegacy.senderNostrPubkeyHex == nil)
    }

    @Test func groupStateAlwaysEmitsSignatureV3AndBindsCreatorFingerprint() throws {
        // Even with zero memberRouting entries, makeSigned ALWAYS emits signatureV3.
        let group = makeGroup()
        let v1Signed = try #require(GroupStatePayload.makeSigned(group: group, key: key, sign: creator.sign))
        #expect(v1Signed.signatureV3 != nil)
        let encodedV1 = try #require(v1Signed.encode())
        let fieldsV1 = try #require(GroupTLV.parse(encodedV1))
        #expect(fieldsV1.contains { $0.type == 0x0C })
        #expect(!fieldsV1.contains { $0.type == 0x08 })

        // Co-admin group without memberRouting: signatureV3 binds creatorFingerprint.
        let coAdminGroup = BitchatGroup(
            groupID: groupID,
            name: "co-admin crew",
            epoch: 2,
            members: [creator.member, member.member],
            creatorFingerprint: creator.fingerprint,
            adminFingerprints: [creator.fingerprint, member.fingerprint],
            crewModeEnabled: true
        )
        let coAdminSigned = try #require(GroupStatePayload.makeSigned(
            group: coAdminGroup,
            key: key,
            signerFingerprint: member.fingerprint,
            sign: member.sign
        ))
        #expect(coAdminSigned.signatureV3 != nil)
        #expect(coAdminSigned.verifyAuthorizedSignature())

        // Tampering creatorFingerprint (founder -> co-admin) while keeping signatureV3 MUST fail.
        let swappedWithV3 = GroupStatePayload(
            groupID: coAdminSigned.groupID,
            name: coAdminSigned.name,
            key: coAdminSigned.key,
            epoch: coAdminSigned.epoch,
            members: coAdminSigned.members,
            creatorFingerprint: member.fingerprint,
            adminFingerprints: coAdminSigned.adminFingerprints,
            signerFingerprint: coAdminSigned.signerFingerprint,
            crewModeEnabled: coAdminSigned.crewModeEnabled,
            signature: coAdminSigned.signature,
            signatureV3: coAdminSigned.signatureV3
        )
        #expect(!swappedWithV3.verifyAuthorizedSignature())
        #expect(!swappedWithV3.verifyAuthorizedSignature(authorizedAdmins: [creator.fingerprint, member.fingerprint]))
    }

    @Test func groupStateDecodeRejectsDuplicateOrMalformedKnownTLVsAndDuplicateMembers() throws {
        let group = makeGroup()
        let signed = try #require(GroupStatePayload.makeSigned(group: group, key: key, sign: creator.sign))
        let encoded = try #require(signed.encode())

        // Repeating any known TLV must be rejected. Each one repeats its own valid value,
        // so only the repeated-field check can refuse it.
        var routedCreator = creator.member
        routedCreator.nostrPubkeyHex = try NostrIdentity.generate().publicKeyHex
        let groupWithAllFields = BitchatGroup(
            groupID: groupID,
            name: "co-admin crew",
            epoch: 1,
            members: [routedCreator, member.member],
            creatorFingerprint: creator.fingerprint,
            adminFingerprints: [creator.fingerprint, member.fingerprint],
            crewModeEnabled: true
        )
        let allFields = try #require(
            GroupStatePayload.makeSigned(group: groupWithAllFields, key: key, sign: creator.sign)?.encode()
        )
        #expect(GroupStatePayload.decode(allFields) != nil)
        let knownFields = try #require(GroupTLV.parse(allFields))
        #expect(Set(knownFields.map(\.type)) == Set(0x01...0x0C))
        for (type, value) in knownFields {
            var repeated = allFields
            try GroupTLV.put(type, value, into: &repeated)
            #expect(GroupStatePayload.decode(repeated) == nil, "repeated TLV \(type)")
        }

        // Malformed crewModeEnabled TLV (0x0B with invalid flag byte 0x02) must be rejected.
        var badCrewFlag = encoded
        try GroupTLV.put(0x0B, Data([0x02]), into: &badCrewFlag)
        #expect(GroupStatePayload.decode(badCrewFlag) == nil)

        // Unknown future TLV (0x7F) remains forward-compatible.
        var withFutureTLV = encoded
        try GroupTLV.put(0x7F, Data([0x01, 0x02]), into: &withFutureTLV)
        #expect(GroupStatePayload.decode(withFutureTLV) == signed)

        // Duplicate member fingerprint in roster blob must be rejected.
        let dupRoster = try #require(GroupRosterCoding.encode([creator.member, creator.member]))
        #expect(GroupRosterCoding.decode(dupRoster) == nil)
    }
}
