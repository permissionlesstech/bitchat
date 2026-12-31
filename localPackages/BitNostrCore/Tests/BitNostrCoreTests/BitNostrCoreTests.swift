import BitNostrCore
import BitSecp256k1
import Compression
import CryptoKit
import Foundation
import Testing

@Suite("BitNostrCore")
struct BitNostrCoreTests {

    @Test("Bech32 roundtrips 32-byte npub")
    func bech32Roundtrip() throws {
        let raw = Data((0..<32).map(UInt8.init))
        let encoded = try Bech32.encode(hrp: "npub", data: raw)
        let decoded = try Bech32.decode(encoded)
        #expect(decoded.hrp == "npub")
        #expect(decoded.data == raw)
    }

    @Test("NIP44v2 conversation key and encrypt/decrypt roundtrip")
    func nip44Roundtrip() throws {
        let sender = try BitSecp256k1.SchnorrPrivateKey()
        let recipient = try BitSecp256k1.SchnorrPrivateKey()
        let senderKey = try NIP44v2.conversationKey(
            privateKey: sender.dataRepresentation,
            peerXOnlyPublicKey: recipient.xonlyPublicKey
        )
        let recipientKey = try NIP44v2.conversationKey(
            privateKey: recipient.dataRepresentation,
            peerXOnlyPublicKey: sender.xonlyPublicKey
        )
        #expect(senderKey == recipientKey)
        let payload = try NIP44v2.encrypt(plaintext: "hello bitnostrcore", conversationKey: senderKey)
        #expect(NIP44v2.isLikelyNIP44v2Payload(payload))
        let decrypted = try NIP44v2.decrypt(payload: payload, conversationKey: recipientKey)
        #expect(decrypted == "hello bitnostrcore")
    }

    @Test("NIP44v2 HKDF-Expand, padding boundaries, and error validation")
    func nip44PaddingAndValidation() throws {
        let prk = Data(repeating: 0x0b, count: 32)
        let info = Data("info".utf8)
        #expect(NIP44v2.hkdfExpandSHA256(prk: prk, info: info, outputByteCount: 0).isEmpty)

        let okm76 = NIP44v2.hkdfExpandSHA256(prk: prk, info: info, outputByteCount: 76)
        let keys = try NIP44v2.messageKeys(conversationKey: prk, nonce: Data(repeating: 0x22, count: 32))
        let okmNonce = NIP44v2.hkdfExpandSHA256(prk: prk, info: Data(repeating: 0x22, count: 32), outputByteCount: 76)
        #expect(okm76.count == 76)
        #expect(keys.chachaKey + keys.chachaNonce + keys.hmacKey == okmNonce)

        for length in [1, 32, 33, 256, 513] {
            let raw = Data((0..<length).map { UInt8(truncatingIfNeeded: $0 &+ 1) })
            let padded = try NIP44v2.pad(raw)
            let unpadded = try NIP44v2.unpad(padded)
            #expect(unpadded == raw)
        }

        // Non-zero trailing padding byte must be rejected.
        var tamperedPadding = try NIP44v2.pad(Data("abc".utf8))
        tamperedPadding[tamperedPadding.count - 1] = 0x01
        #expect(throws: NIP44v2.Error.invalidPadding) {
            _ = try NIP44v2.unpad(tamperedPadding)
        }

        // Round-trip across multi-chunk payload and verify invalid UTF-8 rejection.
        let convKey = Data(repeating: 0x5A, count: 32)
        let nonce = Data(repeating: 0x13, count: 32)
        for length in [1, 32, 33, 256, 2048] {
            let body = String(repeating: "a", count: length)
            let sealed = try NIP44v2.encrypt(plaintext: body, conversationKey: convKey, nonce: nonce)
            #expect(try NIP44v2.decrypt(payload: sealed, conversationKey: convKey) == body)
        }

        // Invalid UTF-8 bytes encrypted with a valid MAC must fail with invalidUTF8.
        let invalidUTF8 = Data([0xFF, 0xFE, 0xFD])
        let paddedInvalidUTF8 = try NIP44v2.pad(invalidUTF8)
        let msgKeys = try NIP44v2.messageKeys(conversationKey: convKey, nonce: nonce)
        let ct = NIP44v2.chacha20XOR(data: paddedInvalidUTF8, key: msgKeys.chachaKey, nonce: msgKeys.chachaNonce)
        var macInput = HMAC<SHA256>(key: SymmetricKey(data: msgKeys.hmacKey))
        macInput.update(data: nonce)
        macInput.update(data: ct)
        var frame = Data([NIP44v2.version])
        frame.append(nonce)
        frame.append(ct)
        frame.append(contentsOf: macInput.finalize())
        #expect(throws: NIP44v2.Error.invalidUTF8) {
            _ = try NIP44v2.decrypt(payload: frame.base64EncodedString(), conversationKey: convKey)
        }
    }

    @Test("XChaCha20Poly1305Compat seal and open roundtrip")
    func xchachaRoundtrip() throws {
        let key = Data(repeating: 0x42, count: 32)
        let nonce = Data(repeating: 0x19, count: 24)
        let plaintext = Data("sealed payload".utf8)
        let aad = Data("aad".utf8)
        let box = try XChaCha20Poly1305Compat.seal(plaintext: plaintext, key: key, nonce24: nonce, aad: aad)
        let opened = try XChaCha20Poly1305Compat.open(
            ciphertext: box.ciphertext,
            tag: box.tag,
            key: key,
            nonce24: nonce,
            aad: aad
        )
        #expect(opened == plaintext)
    }

    @Test("NostrEventCrypto hashes canonical NIP-01 JSON and verifies Schnorr signature")
    func nostrEventIDAndSignature() throws {
        let key = try BitSecp256k1.SchnorrPrivateKey()
        let pubHex = NostrEventCrypto.lowercaseHex(key.xonlyPublicKey)
        let tags = [["p", pubHex], ["quote", "hello \"world\"\\line\nnext"]]
        let content = "body with / slash & \"quotes\""
        let createdAt = 1_700_000_000
        let computed = NostrEventCrypto.computeEventID(
            pubkey: pubHex,
            createdAt: createdAt,
            kind: 1,
            tags: tags,
            content: content
        )
        #expect(NostrEventCrypto.isLowercaseHex(computed.idHex, expectedUTF8Count: 64))

        let sig = try key.sign(message: [UInt8](computed.digest), auxiliaryRand: [UInt8](repeating: 7, count: 32))
        #expect(
            NostrEventCrypto.verifyEventSignature(
                idHex: computed.idHex,
                pubkeyHex: pubHex,
                pubkeyData: key.xonlyPublicKey,
                createdAt: createdAt,
                kind: 1,
                tags: tags,
                content: content,
                signatureData: sig
            )
        )
        #expect(
            !NostrEventCrypto.verifyEventSignature(
                idHex: computed.idHex,
                pubkeyHex: pubHex,
                pubkeyData: key.xonlyPublicKey,
                createdAt: createdAt,
                kind: 1,
                tags: tags,
                content: content + "!",
                signatureData: sig
            )
        )
    }

    @Test("EmbeddedBitChatCodec decodes private message TLV and zlib payloads")
    func embeddedBitChatCodecRoundtrip() {
        var tlv = Data()
        let idBytes = Array("msg-42".utf8)
        let contentBytes = Array("meet at camp".utf8)
        tlv.append(0x00)
        tlv.append(UInt8(idBytes.count))
        tlv.append(contentsOf: idBytes)
        tlv.append(0x01)
        tlv.append(UInt8(contentBytes.count))
        tlv.append(contentsOf: contentBytes)

        let decoded = EmbeddedBitChatCodec.decodePrivateMessageTLV(tlv, maxPlaintextBytes: 4096)
        #expect(decoded.messageID == "msg-42")
        #expect(decoded.content == "meet at camp")

        #expect(EmbeddedBitChatCodec.isFavoriteControlContent("[FAVORITED]"))
        #expect(EmbeddedBitChatCodec.isFavoriteControlContent("[FAVORITED]:npub1test"))
        #expect(!EmbeddedBitChatCodec.isFavoriteControlContent("[FAVORITED] hello"))

        let raw = Data(repeating: 0x41, count: 128)
        var compressed = Data(count: 256)
        let written = compressed.withUnsafeMutableBytes { dst in
            raw.withUnsafeBytes { src in
                compression_encode_buffer(
                    dst.bindMemory(to: UInt8.self).baseAddress!, 256,
                    src.bindMemory(to: UInt8.self).baseAddress!, raw.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        compressed.count = written
        var framed = Data([0x00, 0x80]) // v1 2-byte big-endian length 128
        framed.append(compressed)
        let inflated = EmbeddedBitChatCodec.decompressEmbeddedPayload(framed[...], version: 1, maxDecompressedBytes: 512)
        #expect(inflated == raw)
    }

    @Test("SealedEnvelopeCodec roundtrips raw, magic+AAD, and legacy empty-AAD fallback")
    func sealedEnvelopeCodecRoundtrip() throws {
        struct Record: Codable, Equatable {
            let id: String
            let value: Int
        }
        let key = SymmetricKey(size: .bits256)
        let magic = Data("TEST".utf8)
        let aad = Data("domain-aad-v1".utf8)
        let record = Record(id: "r1", value: 42)

        // Magic + AAD roundtrip
        let sealedWithMagic = try SealedEnvelopeCodec.sealJSON(record, using: key, magic: magic, aad: aad)
        #expect(sealedWithMagic.starts(with: magic))
        let decoded = try SealedEnvelopeCodec.openJSON(Record.self, from: sealedWithMagic, using: key, magic: magic, aad: aad)
        #expect(decoded == record)

        // Wrong magic fails
        #expect(throws: Error.self) {
            _ = try SealedEnvelopeCodec.openJSON(Record.self, from: sealedWithMagic, using: key, magic: Data("NOPE".utf8), aad: aad)
        }

        // Wrong AAD fails when fallback disabled
        #expect(throws: Error.self) {
            _ = try SealedEnvelopeCodec.openJSON(Record.self, from: sealedWithMagic, using: key, magic: magic, aad: Data("other".utf8))
        }

        // Pre-AAD legacy file succeeds when fallbackToEmptyAAD is enabled
        let legacyRaw = try SealedEnvelopeCodec.sealJSON(record, using: key)
        let migrated = try SealedEnvelopeCodec.openJSON(
            Record.self,
            from: legacyRaw,
            using: key,
            aad: aad,
            fallbackToEmptyAAD: true
        )
        #expect(migrated == record)

        // Pre-AAD legacy file rejected when fallbackToEmptyAAD is false
        #expect(throws: Error.self) {
            _ = try SealedEnvelopeCodec.openJSON(
                Record.self,
                from: legacyRaw,
                using: key,
                aad: aad,
                fallbackToEmptyAAD: false
            )
        }
    }
}
