//
// NIP44v2Tests.swift
// bitchatTests
//
// Spec test vectors and interoperability tests for NIP-44 v2 & NIP-17/NIP-59.
//

import BitSecp256k1
import CryptoKit
import Foundation
import Testing
@testable import bitchat

struct NIP44v2Tests {

    // Official NIP-44 v2 conversation key vector from nip44.vectors.json
    @Test func officialConversationKeyVector() throws {
        let sec1 = try #require(Data(hexString: "0000000000000000000000000000000000000000000000000000000000000001"))
        let sec2 = try #require(Data(hexString: "0000000000000000000000000000000000000000000000000000000000000002"))
        let key1 = try BitSecp256k1.SchnorrPrivateKey(dataRepresentation: sec1)
        let key2 = try BitSecp256k1.SchnorrPrivateKey(dataRepresentation: sec2)

        let conv12 = try NIP44v2.conversationKey(privateKey: sec1, peerXOnlyPublicKey: key2.xonlyPublicKey)
        let conv21 = try NIP44v2.conversationKey(privateKey: sec2, peerXOnlyPublicKey: key1.xonlyPublicKey)

        #expect(conv12 == conv21)
        #expect(conv12.hexEncodedString() == "c41c775356fd92eadc63ff5a0dc1da211b268cbea22316767095b2871ea1412d")
    }

    // Official NIP-44 v2 encryption vector from nip44.vectors.json (plaintext = "a")
    @Test func officialEncryptDecryptVector() throws {
        let sec1 = try #require(Data(hexString: "0000000000000000000000000000000000000000000000000000000000000001"))
        let sec2 = try #require(Data(hexString: "0000000000000000000000000000000000000000000000000000000000000002"))
        let key2 = try BitSecp256k1.SchnorrPrivateKey(dataRepresentation: sec2)
        let convKey = try NIP44v2.conversationKey(privateKey: sec1, peerXOnlyPublicKey: key2.xonlyPublicKey)
        let nonce = try #require(Data(hexString: "0000000000000000000000000000000000000000000000000000000000000001"))
        let expectedPayload = "AgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABee0G5VSK0/9YypIObAtDKfYEAjD35uVkHyB0F4DwrcNaCXlCWZKaArsGrY6M9wnuTMxWfp1RTN9Xga8no+kF5Vsb"

        let encrypted = try NIP44v2.encrypt(plaintext: "a", conversationKey: convKey, nonce: nonce)
        #expect(encrypted == expectedPayload)

        let decrypted = try NIP44v2.decrypt(payload: expectedPayload, conversationKey: convKey)
        #expect(decrypted == "a")
    }

    @Test func paddingLengthScheduleMatchesSpec() throws {
        let cases: [(Int, Int)] = [
            (1, 32), (16, 32), (32, 32),
            (33, 64), (37, 64), (64, 64),
            (65, 96), (96, 96), (97, 128),
            (224, 224), (225, 256), (256, 256),
            (257, 320), (320, 320), (321, 384),
            (512, 512), (513, 640), (1024, 1024),
            (65535, 65536)
        ]
        for (input, expected) in cases {
            #expect(try NIP44v2.calcPaddedLength(input) == expected)
        }
    }

    @Test func decryptRejectsTamperedMACAndUnsupportedVersion() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let convKey = try NIP44v2.conversationKey(
            privateKey: sender.privateKey,
            peerXOnlyPublicKey: recipient.publicKey
        )
        let encrypted = try NIP44v2.encrypt(plaintext: "hello nip44", conversationKey: convKey)
        var raw = try #require(Data(base64Encoded: encrypted))

        // Tamper MAC byte
        var badMAC = raw
        badMAC[badMAC.count - 1] ^= 0x01
        #expect(throws: NIP44v2.Error.invalidMAC) {
            _ = try NIP44v2.decrypt(payload: badMAC.base64EncodedString(), conversationKey: convKey)
        }

        // Unsupported version byte
        raw[0] = 0x01
        #expect(throws: NIP44v2.Error.unsupportedVersion(0x01)) {
            _ = try NIP44v2.decrypt(payload: raw.base64EncodedString(), conversationKey: convKey)
        }
    }

    @Test func standardNIP17GiftWrapRoundTripAndSelfCopy() throws {
        let alice = try NostrIdentity.generate()
        let bob = try NostrIdentity.generate()
        let body = "Hello from a standard NIP-17 client! " + String(repeating: "🌐", count: 80)

        let giftWrap = try NostrProtocol.createNIP17PrivateMessage(
            content: body,
            recipientPubkey: bob.publicKeyHex,
            senderIdentity: alice
        )
        #expect(!giftWrap.content.hasPrefix("v2:"))
        #expect(NIP44v2.isLikelyNIP44v2Payload(giftWrap.content))

        let decrypted = try NostrProtocol.decryptPrivateMessageDetailed(
            giftWrap: giftWrap,
            recipientIdentity: bob
        )
        #expect(decrypted.content == body)
        #expect(decrypted.senderPubkey == alice.publicKeyHex)
        #expect(decrypted.format == .nip44v2)
        #expect(decrypted.rumorID.count == 64)
        #expect(decrypted.rumorTags.contains(where: { $0 == ["p", bob.publicKeyHex] }))

        // Multi-device NIP-17 self-copy addressed to Alice herself preserves original message ID
        let originalMessageID = "bitchat-local-uuid-1234"
        let selfCopy = try NostrProtocol.createNIP17SelfCopy(
            content: body,
            peerRecipientPubkey: bob.publicKeyHex,
            senderIdentity: alice,
            originalMessageID: originalMessageID
        )
        let openedSelf = try NostrProtocol.decryptPrivateMessageDetailed(
            giftWrap: selfCopy,
            recipientIdentity: alice
        )
        #expect(openedSelf.content == body)
        #expect(openedSelf.senderPubkey == alice.publicKeyHex)
        #expect(openedSelf.firstPeerRecipientPubkey(excluding: alice.publicKeyHex) == bob.publicKeyHex)
        #expect(openedSelf.originalMessageID == originalMessageID)

        // Retrying a NIP-17 send with the cached rumorCreatedAt preserves the exact kind-14 rumor ID
        // even when the outer gift wrap is regenerated with fresh ephemeral keys.
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_123)
        let firstWrap = try NostrProtocol.createNIP17PrivateMessage(
            content: body,
            recipientPubkey: bob.publicKeyHex,
            senderIdentity: alice,
            rumorCreatedAt: fixedDate
        )
        let retryWrap = try NostrProtocol.createNIP17PrivateMessage(
            content: body,
            recipientPubkey: bob.publicKeyHex,
            senderIdentity: alice,
            rumorCreatedAt: fixedDate
        )
        #expect(firstWrap.id != retryWrap.id)
        let firstOpened = try NostrProtocol.decryptPrivateMessageDetailed(giftWrap: firstWrap, recipientIdentity: bob)
        let retryOpened = try NostrProtocol.decryptPrivateMessageDetailed(giftWrap: retryWrap, recipientIdentity: bob)
        #expect(firstOpened.rumorID == retryOpened.rumorID)
    }

    @Test func dmRelayListKind10050RoundTrip() throws {
        let alice = try NostrIdentity.generate()
        let event = try NostrProtocol.createDMRelayListEvent(
            relayURLs: ["wss://relay.damus.io", "wss://nos.lol", "http://insecure.example"],
            senderIdentity: alice
        )
        #expect(event.kind == NostrProtocol.EventKind.dmRelayList.rawValue)
        let parsed = NostrProtocol.parseDMRelayList(from: event)
        #expect(parsed == ["wss://relay.damus.io", "wss://nos.lol"])
    }

    @Test func peerInteropStoreRecordsAndResetsOnPanic() {
        let store = NostrPeerInteropStore()
        let pubkey = String(repeating: "a", count: 64)
        store.recordMode(.standardNIP17Plaintext, forPubkeyHex: pubkey)
        store.recordDMRelays(["wss://relay.damus.io"], forPubkeyHex: pubkey)

        #expect(store.mode(forPubkeyHex: pubkey) == .standardNIP17Plaintext)
        #expect(store.dmRelays(forPubkeyHex: pubkey) == ["wss://relay.damus.io"])

        store.resetForPanic()
        #expect(store.mode(forPubkeyHex: pubkey) == nil)
        #expect(store.dmRelays(forPubkeyHex: pubkey).isEmpty)
    }

    @Test func selfCopyPreservesExplicitPeerWireModeAndOmitsModeWhenUnspecified() throws {
        let own = try NostrIdentity.generate()
        let legacyPeer = try NostrIdentity.generate()
        let nip17Peer = try NostrIdentity.generate()

        let legacySelfCopy = try NostrProtocol.createNIP17SelfCopy(
            content: "legacy bitChat outgoing copy",
            peerRecipientPubkey: legacyPeer.publicKeyHex,
            senderIdentity: own,
            originalMessageID: "mid-legacy-1",
            peerWireMode: .bitchatLegacyV2
        )
        let decryptedLegacy = try NostrProtocol.decryptPrivateMessageDetailed(
            giftWrap: legacySelfCopy,
            recipientIdentity: own
        )
        #expect(decryptedLegacy.firstPeerRecipientPubkey(excluding: own.publicKeyHex) == legacyPeer.publicKeyHex.lowercased())
        #expect(decryptedLegacy.originalMessageID == "mid-legacy-1")
        #expect(decryptedLegacy.selfCopyPeerWireMode == .bitchatLegacyV2)

        let standardSelfCopy = try NostrProtocol.createNIP17SelfCopy(
            content: "standard NIP-17 outgoing copy",
            peerRecipientPubkey: nip17Peer.publicKeyHex,
            senderIdentity: own,
            originalMessageID: "mid-nip17-1",
            peerWireMode: .standardNIP17Plaintext
        )
        let decryptedStandard = try NostrProtocol.decryptPrivateMessageDetailed(
            giftWrap: standardSelfCopy,
            recipientIdentity: own
        )
        #expect(decryptedStandard.selfCopyPeerWireMode == .standardNIP17Plaintext)

        let untaggedSelfCopy = try NostrProtocol.createNIP17SelfCopy(
            content: "third-party client self-copy",
            peerRecipientPubkey: legacyPeer.publicKeyHex,
            senderIdentity: own
        )
        let decryptedUntagged = try NostrProtocol.decryptPrivateMessageDetailed(
            giftWrap: untaggedSelfCopy,
            recipientIdentity: own
        )
        #expect(decryptedUntagged.selfCopyPeerWireMode == nil)
    }

    @Test func paddingLengthMatchesReferenceFormulaAcrossBuckets() throws {
        func referenceCalcPaddedLength(_ unpaddedLength: Int) -> Int {
            if unpaddedLength <= 32 { return 32 }
            let nextPower = 1 << (Int(floor(log2(Double(unpaddedLength - 1)))) + 1)
            let chunk = nextPower <= 256 ? 32 : nextPower / 8
            return chunk * (((unpaddedLength - 1) / chunk) + 1)
        }

        for length in 1...1025 {
            #expect(try NIP44v2.calcPaddedLength(length) == referenceCalcPaddedLength(length))
        }
        for boundary in [2047, 2048, 2049, 4096, 4097, 8192, 16384, 32768, 65534, 65535] {
            #expect(try NIP44v2.calcPaddedLength(boundary) == referenceCalcPaddedLength(boundary))
        }
        #expect(throws: NIP44v2.Error.invalidPlaintextLength) {
            _ = try NIP44v2.calcPaddedLength(0)
        }
        #expect(throws: NIP44v2.Error.invalidPlaintextLength) {
            _ = try NIP44v2.calcPaddedLength(NIP44v2.maxPlaintextSize + 1)
        }
    }

    @Test func encryptDecryptRoundTripsAcrossSizesAndBoundaryErrors() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let convKey = try NIP44v2.conversationKey(
            privateKey: sender.privateKey,
            peerXOnlyPublicKey: recipient.publicKey
        )

        let payloads = [
            "x",
            String(repeating: "a", count: 32),
            String(repeating: "b", count: 33),
            String(repeating: "c", count: 256),
            String(repeating: "d", count: 257),
            String(repeating: "🚀", count: 500),
            String(repeating: "z", count: NIP44v2.maxPlaintextSize)
        ]

        for plaintext in payloads {
            let encrypted = try NIP44v2.encrypt(plaintext: plaintext, conversationKey: convKey)
            let decrypted = try NIP44v2.decrypt(payload: encrypted, conversationKey: convKey)
            #expect(decrypted == plaintext)
        }

        #expect(throws: NIP44v2.Error.invalidPlaintextLength) {
            _ = try NIP44v2.encrypt(plaintext: "", conversationKey: convKey)
        }
        #expect(throws: NIP44v2.Error.invalidPlaintextLength) {
            _ = try NIP44v2.encrypt(plaintext: String(repeating: "a", count: NIP44v2.maxPlaintextSize + 1), conversationKey: convKey)
        }
        #expect(throws: NIP44v2.Error.invalidNonceLength) {
            _ = try NIP44v2.encrypt(plaintext: "hi", conversationKey: convKey, nonce: Data(repeating: 0, count: 31))
        }
        #expect(throws: NIP44v2.Error.invalidKeyLength) {
            _ = try NIP44v2.encrypt(plaintext: "hi", conversationKey: Data(repeating: 0, count: 31))
        }
        #expect(throws: NIP44v2.Error.invalidPayload) {
            _ = try NIP44v2.decrypt(payload: "#unsupported", conversationKey: convKey)
        }
    }

    @Test func padUnpadValidatesSlicesAndTrailingZeros() throws {
        let input = Data("hello-nip44-slice".utf8)
        let padded = try NIP44v2.pad(input)
        // Verify slice with non-zero startIndex decodes cleanly.
        let prefixed = Data([0xFF, 0xEE]) + padded
        let slice = prefixed.dropFirst(2)
        #expect(try NIP44v2.unpad(slice) == input)

        // Corrupt a trailing zero padding byte and verify rejection.
        var nonZeroPad = padded
        nonZeroPad[nonZeroPad.count - 1] = 0x01
        #expect(throws: NIP44v2.Error.invalidPadding) {
            _ = try NIP44v2.unpad(nonZeroPad)
        }

        // Corrupt declared length beyond buffer size.
        var badLen = padded
        badLen[0] = 0x01
        badLen[1] = 0x00
        #expect(throws: NIP44v2.Error.invalidPadding) {
            _ = try NIP44v2.unpad(badLen)
        }
    }

    @Test func decryptRejectsInvalidUTF8Plaintext() throws {
        let convKey = Data(repeating: 0x11, count: 32)
        let nonce = Data(repeating: 0x22, count: 32)
        let keys = try NIP44v2.messageKeys(conversationKey: convKey, nonce: nonce)

        // Valid NIP-44 padding over invalid UTF-8 bytes (0xFF, 0xFE).
        let invalidUTF8 = Data([0xFF, 0xFE])
        let padded = try NIP44v2.pad(invalidUTF8)
        let ciphertext = NIP44v2.chacha20XOR(data: padded, key: keys.chachaKey, nonce: keys.chachaNonce)

        let macInput = nonce + ciphertext
        var hmac = HMAC<SHA256>(key: SymmetricKey(data: keys.hmacKey))
        hmac.update(data: macInput)
        let tag = Data(hmac.finalize())

        var payload = Data([NIP44v2.version])
        payload.append(nonce)
        payload.append(ciphertext)
        payload.append(tag)

        #expect(throws: NIP44v2.Error.invalidUTF8) {
            _ = try NIP44v2.decrypt(payload: payload.base64EncodedString(), conversationKey: convKey)
        }
    }

    @Test func hkdfExpandMatchesCryptoKitAcrossLengths() {
        let prk = Data((0..<32).map { UInt8($0) })
        let infos = [Data(), Data("nip44-v2".utf8), Data((0..<40).map { UInt8($0 &* 3) })]
        for info in infos {
            #expect(NIP44v2.hkdfExpandSHA256(prk: prk, info: info, outputByteCount: 0).isEmpty)
            for count in [1, 16, 32, 33, 76, 128] {
                let actual = NIP44v2.hkdfExpandSHA256(prk: prk, info: info, outputByteCount: count)
                let expectedKey = HKDF<SHA256>.expand(
                    pseudoRandomKey: SymmetricKey(data: prk),
                    info: info,
                    outputByteCount: count
                )
                let expected = expectedKey.withUnsafeBytes { Data($0) }
                #expect(actual == expected)
            }
        }
    }
}
