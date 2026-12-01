//
// NIP44v2Tests.swift
// bitchatTests
//
// Spec test vectors and interoperability tests for NIP-44 v2 & NIP-17/NIP-59.
//

import BitSecp256k1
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

    @Test func multibytePlaintextRoundTripsThroughContiguousUTF8() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let convKey = try NIP44v2.conversationKey(
            privateKey: sender.privateKey,
            peerXOnlyPublicKey: recipient.publicKey
        )
        let plaintext = "caf\u{00E9} \u{1F511}"
        let encrypted = try NIP44v2.encrypt(plaintext: plaintext, conversationKey: convKey)
        let asData = try NIP44v2.decryptUTF8Data(payload: encrypted, conversationKey: convKey)
        #expect(String(decoding: asData, as: UTF8.self) == plaintext)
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

    @Test func encryptPlaintextDataAndDecryptUTF8DataRoundTripAtBoundaries() throws {
        let sec1 = try #require(Data(hexString: "0000000000000000000000000000000000000000000000000000000000000001"))
        let sec2 = try #require(Data(hexString: "0000000000000000000000000000000000000000000000000000000000000002"))
        let key2 = try BitSecp256k1.SchnorrPrivateKey(dataRepresentation: sec2)
        let convKey = try NIP44v2.conversationKey(privateKey: sec1, peerXOnlyPublicKey: key2.xonlyPublicKey)

        let samples = [
            "a",
            String(repeating: "x", count: 32),
            String(repeating: "y", count: 33),
            String(repeating: "z", count: 256),
            String(repeating: "w", count: 257),
            "Mixed ASCII + UTF-8 🔐🌐🚀 end"
        ]
        for sample in samples {
            let sampleData = Data(sample.utf8)
            let fromString = try NIP44v2.encrypt(
                plaintext: sample,
                conversationKey: convKey,
                nonce: Data(repeating: 0x42, count: 32)
            )
            let fromData = try NIP44v2.encrypt(
                plaintextData: sampleData,
                conversationKey: convKey,
                nonce: Data(repeating: 0x42, count: 32)
            )
            #expect(fromString == fromData)
            #expect(try NIP44v2.decrypt(payload: fromData, conversationKey: convKey) == sample)
            #expect(try NIP44v2.decryptUTF8Data(payload: fromData, conversationKey: convKey) == sampleData)
        }
    }

    @Test func decryptAndDecryptUTF8DataRejectInvalidUTF8() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let convKey = try NIP44v2.conversationKey(
            privateKey: sender.privateKey,
            peerXOnlyPublicKey: recipient.publicKey
        )

        let invalidUTF8Samples: [Data] = [
            Data([0xFF]),
            Data([0x80]),
            Data([0xED, 0xA0, 0x80]), // UTF-16 high surrogate
            Data("hello ".utf8) + Data([0xF0, 0x9F, 0x8C]) // truncated 4-byte emoji
        ]

        for bad in invalidUTF8Samples {
            let payload = try NIP44v2.encrypt(plaintextData: bad, conversationKey: convKey)
            #expect(throws: NIP44v2.Error.invalidUTF8) {
                _ = try NIP44v2.decrypt(payload: payload, conversationKey: convKey)
            }
            #expect(throws: NIP44v2.Error.invalidUTF8) {
                _ = try NIP44v2.decryptUTF8Data(payload: payload, conversationKey: convKey)
            }
        }
    }

    @Test func unpadHandlesNonZeroStartIndexSliceAndRejectsBadPadding() throws {
        let plaintext = Data("hello".utf8)
        let padded = try NIP44v2.pad(plaintext)
        let prefixed = Data([0xAA, 0xBB, 0xCC]) + padded
        let slice = prefixed.dropFirst(3)
        #expect(try NIP44v2.unpad(slice) == plaintext)

        var corruptedPad = padded
        corruptedPad[corruptedPad.count - 1] = 0x01
        #expect(throws: NIP44v2.Error.invalidPadding) {
            _ = try NIP44v2.unpad(corruptedPad)
        }
    }

    @Test func isValidUTF8MatchesFoundationStringValidation() {
        let samples: [(Data, Bool)] = [
            (Data(), true),
            (Data("pure ascii 1234567890!@#".utf8), true),
            (Data("ASCII prefix >16 bytes + 🚀🌐".utf8), true),
            (Data([0xC2, 0xA2]), true),
            (Data([0xC0, 0xAF]), false), // overlong slash
            (Data([0xED, 0xA0, 0x80]), false), // surrogate
            (Data([0xF4, 0x90, 0x80, 0x80]), false), // > U+10FFFF
            (Data("0123456789abcdef".utf8) + Data([0xFF]), false)
        ]
        for (bytes, expected) in samples {
            #expect(NIP44v2.isValidUTF8(bytes) == expected)
            #expect((String(data: bytes, encoding: .utf8) != nil) == expected)
        }
    }
}
