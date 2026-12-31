//
// NIP44v2Tests.swift
// bitchatTests
//
// Spec test vectors and interoperability tests for NIP-44 v2 & NIP-17/NIP-59.
//

import BitNostrCore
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

    @Test func dmRelayListIsPublishedOnlyOnChangeAndNeverInStealth() throws {
        let alice = try NostrIdentity.generate()
        let relays = ["wss://relay.damus.io", "wss://nos.lol"]

        let first = try #require(DMRelayListPublisher.update(
            identity: alice, relays: relays, mode: .everyday, lastDigest: nil
        ))
        #expect(first.event.pubkey == alice.publicKeyHex)
        #expect(NostrProtocol.parseDMRelayList(from: first.event) == relays)

        // Same identity and relays: nothing to publish, so relays see no per-launch event.
        #expect(DMRelayListPublisher.update(
            identity: alice, relays: relays, mode: .everyday, lastDigest: first.digest
        ) == nil)
        // A changed relay set publishes again.
        #expect(DMRelayListPublisher.update(
            identity: alice, relays: relays + ["wss://offchain.pub"], mode: .everyday, lastDigest: first.digest
        ) != nil)
        // Stealth Mode and an empty relay list never publish.
        #expect(DMRelayListPublisher.update(
            identity: alice, relays: relays, mode: .stealth, lastDigest: nil
        ) == nil)
        #expect(DMRelayListPublisher.update(
            identity: alice, relays: [], mode: .everyday, lastDigest: nil
        ) == nil)
    }

    @Test @MainActor func dmRelayListDigestIsStoredOnlyAfterARelayAccepts() throws {
        let suiteName = "dm-relay-list-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let publisher = DMRelayListPublisher(defaults: defaults)
        let alice = try NostrIdentity.generate()
        let bob = try NostrIdentity.generate()
        let relays = ["wss://relay.damus.io", "wss://nos.lol"]
        var sent: [NostrEvent] = []
        var answers: [(Bool) -> Void] = []
        var stillCurrent = true
        func publish(as identity: NostrIdentity) {
            publisher.publishIfChanged(
                identity: identity,
                relays: relays,
                mode: .everyday,
                send: { event, answer in
                    sent.append(event)
                    answers.append(answer)
                },
                isStillCurrent: { stillCurrent }
            )
        }

        // No relay has answered yet: nothing is stored, and a second call does not send again.
        publish(as: alice)
        publish(as: alice)
        #expect(sent.count == 1)
        #expect(defaults.string(forKey: DMRelayListPublisher.digestKey) == nil)

        // No relay accepted it, so the next call sends it again.
        answers[0](false)
        #expect(defaults.string(forKey: DMRelayListPublisher.digestKey) == nil)
        publish(as: alice)
        #expect(sent.count == 2)

        // A relay accepted it: the digest is stored, and the next call sends nothing.
        answers[1](true)
        let aliceDigest = try #require(defaults.string(forKey: DMRelayListPublisher.digestKey))
        publish(as: alice)
        #expect(sent.count == 2)

        // The identity changed before the relay answered (for example a panic wipe): nothing is stored.
        publish(as: bob)
        #expect(sent.count == 3)
        stillCurrent = false
        answers[2](true)
        #expect(defaults.string(forKey: DMRelayListPublisher.digestKey) == aliceDigest)
    }

    @Test @MainActor func dmRelayListResetClearsDigestAndIgnoresStaleCallbacks() throws {
        let suiteName = "dm-relay-list-reset-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let publisher = DMRelayListPublisher(defaults: defaults)
        let alice = try NostrIdentity.generate()
        let bob = try NostrIdentity.generate()
        let relays = ["wss://relay.damus.io", "wss://nos.lol"]
        var sent: [NostrEvent] = []
        var answers: [(Bool) -> Void] = []

        func publish(as identity: NostrIdentity) {
            publisher.publishIfChanged(
                identity: identity,
                relays: relays,
                mode: .everyday,
                send: { event, answer in
                    sent.append(event)
                    answers.append(answer)
                },
                isStillCurrent: { true }
            )
        }

        // Alice publishes and relay accepts -> digest stored.
        publish(as: alice)
        answers[0](true)
        let aliceDigest = try #require(defaults.string(forKey: DMRelayListPublisher.digestKey))

        // Start an in-flight publish for Bob, then reset (simulating identity replacement).
        publish(as: bob)
        #expect(sent.count == 2)
        publisher.reset()
        #expect(defaults.string(forKey: DMRelayListPublisher.digestKey) == nil)

        // Pre-reset callback arriving after reset must not store Bob's digest.
        answers[1](true)
        #expect(defaults.string(forKey: DMRelayListPublisher.digestKey) == nil)

        // Re-publishing Alice immediately after reset sends a fresh event and stores her digest once accepted.
        publish(as: alice)
        #expect(sent.count == 3)
        #expect(sent[2].pubkey == alice.publicKeyHex)
        answers[2](true)
        #expect(defaults.string(forKey: DMRelayListPublisher.digestKey) == aliceDigest)
    }

    @Test @MainActor func dmRelayListPublisherResetForPanicUnblocksPostWipePublish() throws {
        let suiteName = "dm-relay-list-panic-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let publisher = DMRelayListPublisher(defaults: defaults)
        let preWipeIdentity = try NostrIdentity.generate()
        let relays = ["wss://relay.damus.io", "wss://nos.lol"]
        var sentCount = 0

        // Simulate an in-flight publish whose completion is dropped without firing
        // when `NostrRelayManager.resetForPanicWipe()` clears `confirmedSends`.
        publisher.publishIfChanged(
            identity: preWipeIdentity,
            relays: relays,
            mode: .everyday,
            send: { _, _ in sentCount += 1 },
            isStillCurrent: { true }
        )
        #expect(sentCount == 1)

        // Without `resetForPanic()`, `digestInFlight` blocks re-sending the same digest.
        publisher.publishIfChanged(
            identity: preWipeIdentity,
            relays: relays,
            mode: .everyday,
            send: { _, _ in sentCount += 1 },
            isStillCurrent: { true }
        )
        #expect(sentCount == 1)

        publisher.resetForPanic()
        publisher.publishIfChanged(
            identity: preWipeIdentity,
            relays: relays,
            mode: .everyday,
            send: { _, _ in sentCount += 1 },
            isStillCurrent: { true }
        )
        #expect(sentCount == 2)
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

    @Test func roundTripsPaddingBoundariesAndRejectsInvalidInputs() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let convKey = try NIP44v2.conversationKey(
            privateKey: sender.privateKey,
            peerXOnlyPublicKey: recipient.publicKey
        )

        for size in [1, 32, 33, 64, 256, 2048] {
            let text = String(repeating: "x", count: size)
            let encrypted = try NIP44v2.encrypt(plaintext: text, conversationKey: convKey)
            #expect(try NIP44v2.decrypt(payload: encrypted, conversationKey: convKey) == text)
        }

        #expect(throws: NIP44v2.Error.invalidPlaintextLength) {
            _ = try NIP44v2.encrypt(plaintext: "", conversationKey: convKey)
        }
        #expect(throws: NIP44v2.Error.invalidKeyLength) {
            _ = try NIP44v2.encrypt(plaintext: "a", conversationKey: Data(repeating: 1, count: 16))
        }
        #expect(throws: NIP44v2.Error.invalidNonceLength) {
            _ = try NIP44v2.encrypt(plaintext: "a", conversationKey: convKey, nonce: Data(repeating: 1, count: 12))
        }
        #expect(throws: NIP44v2.Error.invalidPayload) {
            _ = try NIP44v2.decrypt(payload: "#notice", conversationKey: convKey)
        }
    }
}
