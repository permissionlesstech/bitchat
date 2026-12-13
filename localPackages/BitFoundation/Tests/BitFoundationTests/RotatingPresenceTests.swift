import CryptoKit
import Foundation
import Testing
@testable import BitFoundation

struct RotatingPresenceTests {
    private let date = Date(timeIntervalSince1970: 360000)
    private let seed = Data(1...32)

    @Test func clockBeforeUnixEpochClampsBothBindingAndHintToZero() throws {
        let before = Date(timeIntervalSince1970: -3_601)
        let alice = Curve25519.KeyAgreement.PrivateKey()
        let bob = Curve25519.KeyAgreement.PrivateKey()
        let signing = Curve25519.Signing.PrivateKey()
        let binding = try RotatingPresence.binding(local: alice, signing: signing, at: before)
        let presence = try #require(RotatingPresence(
            binding: binding, remoteStatic: alice.publicKey.rawRepresentation,
            signingKey: signing.publicKey.rawRepresentation, local: bob, at: before
        ))
        #expect(presence.epoch == 0)
        #expect(presence.outgoing.timestamp == 0)
        #expect(AnnounceV2Packet.decode(from: presence.outgoing.payload)?.epoch == 0)
    }

    @Test func jointAndroidVectors() throws {
        let local = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: seed)
        let signing = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let binding = try RotatingPresence.binding(local: local, signing: signing, at: date)
        // Ed25519 signers may randomize the nonce. Both signatures must
        // verify over the same bytes, even when their encodings differ.
        let vector = try #require(Data(hexString:
            "00000064f7c08c528506a3745b1235d4fd4ff0bdef76007578dc83141e34a2014f249aeb5df3e50c7d30199b2fe1c92f7a3674a6170a1b8db3e9213aeac6fa3690fb4b5e7e4432ca69d28a0e"))
        #expect(binding.prefix(12) == vector.prefix(12))
        let recipient = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(41...72))
        let direct = try #require(Data(hexString:
            "012c010000000015752a0000004cf7c08c528506a37401040000006402407a9ee8c49eef3473000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363703020040"))
        let frame = try #require(BinaryProtocol.decode(direct))
        for offer in [binding, vector] {
            let received = RotatingPresence(
                binding: offer, remoteStatic: local.publicKey.rawRepresentation,
                signingKey: signing.publicKey.rawRepresentation, local: recipient, at: date
            )
            let verified = try #require(received)
            #expect(verified.matches(frame, at: date))
        }
        let tags = try #require(Data(hexString: "4568f61d61d6cbfb5313c7731f629959"))
        let payload = try #require(AnnounceV2Packet(
            epoch: 100, tagBlock: tags + Data(0..<48), capabilities: .peerIDRotation
        ).encode())
        let packet = BitchatPacket(
            type: MessageType.announceV2.rawValue, senderID: Data(binding[4..<12]),
            recipientID: nil, timestamp: 1_700_000_000_000, payload: payload, signature: nil, ttl: 3
        )
        let bytes = try #require(packet.toBinaryData(padding: false))
        #expect(bytes.hexEncodedString() ==
            "012c030000018bcfe5680000004cf7c08c528506a37401040000006402404568f61d61d6cbfb5313c7731f629959000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f03020040")
        #expect(AnnounceV2Packet.decode(from: payload + payload) == nil)
        #expect(AnnounceV2Packet.decode(from: payload + Data([4, 1, 0xff])) == nil)
        #expect(AnnounceV2Packet.decode(from: payload + Data([3, 1, 1])) == nil)
    }

    @Test func authenticatedOffersRecognizeOnlyBoundDirectFrames() throws {
        let alice = Curve25519.KeyAgreement.PrivateKey()
        let bob = Curve25519.KeyAgreement.PrivateKey()
        let keyA = Curve25519.Signing.PrivateKey()
        let keyB = Curve25519.Signing.PrivateKey()
        let offerA = try RotatingPresence.binding(local: alice, signing: keyA, at: date)
        let offerB = try RotatingPresence.binding(local: bob, signing: keyB, at: date)
        func receive(_ binding: Data, _ at: Date) -> RotatingPresence? {
            RotatingPresence(binding: binding, remoteStatic: alice.publicKey.rawRepresentation,
                             signingKey: keyA.publicKey.rawRepresentation, local: bob, at: at)
        }
        let b = try #require(receive(offerA, date))
        let a = try #require(RotatingPresence(
            binding: offerB, remoteStatic: bob.publicKey.rawRepresentation,
            signingKey: keyB.publicKey.rawRepresentation, local: alice, at: date
        ))
        #expect(b.matches(a.outgoing, at: date))
        #expect(a.matches(b.outgoing, at: date.addingTimeInterval(3600)))
        #expect(!a.matches(b.outgoing, at: date.addingTimeInterval(7200)))
        #expect(!a.matches(a.outgoing, at: date))
        var relayed = a.outgoing
        relayed.ttl = 2
        #expect(!b.matches(relayed, at: date))
        var bad = offerA
        bad[5] ^= 1
        #expect(receive(bad, date) == nil)
        #expect(receive(offerA, date.addingTimeInterval(7200)) == nil)
        let next = try RotatingPresence.binding(local: alice, signing: keyA, at: date.addingTimeInterval(3600))
        #expect(next[4..<12] != offerA[4..<12])
    }
}
