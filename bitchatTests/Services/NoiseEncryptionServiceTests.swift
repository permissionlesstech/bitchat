import CryptoKit
import Foundation
import Testing
import BitFoundation
@testable import bitchat

@Suite("NoiseEncryptionService Tests", .serialized)
struct NoiseEncryptionServiceTests {

    @Test("Encryption status accessors cover all cases")
    func encryptionStatusAccessorsCoverAllCases() {
        #expect(EncryptionStatus.none.icon == "lock.slash")
        #expect(EncryptionStatus.noHandshake.icon == nil)
        #expect(EncryptionStatus.noiseHandshaking.icon == "lock.rotation")
        #expect(EncryptionStatus.noiseSecured.icon == "lock.fill")
        #expect(EncryptionStatus.noiseVerified.icon == "checkmark.seal.fill")

        #expect(!EncryptionStatus.none.description.isEmpty)
        #expect(!EncryptionStatus.noHandshake.description.isEmpty)
        #expect(!EncryptionStatus.noiseHandshaking.description.isEmpty)
        #expect(!EncryptionStatus.noiseSecured.description.isEmpty)
        #expect(!EncryptionStatus.noiseVerified.description.isEmpty)

        #expect(!EncryptionStatus.none.accessibilityDescription.isEmpty)
        #expect(!EncryptionStatus.noHandshake.accessibilityDescription.isEmpty)
        #expect(!EncryptionStatus.noiseHandshaking.accessibilityDescription.isEmpty)
        #expect(!EncryptionStatus.noiseSecured.accessibilityDescription.isEmpty)
        #expect(!EncryptionStatus.noiseVerified.accessibilityDescription.isEmpty)
    }

    @Test("Packet signatures round-trip and detect tampering")
    func announceAndPacketSignaturesRoundTrip() throws {
        let service = makeNoiseService()
        let signingPublicKey = service.getSigningPublicKeyData()
        #expect(!service.verifySignature(Data(repeating: 0x01, count: 64), for: Data("data".utf8), publicKey: Data([1, 2, 3])))

        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data([0, 1, 2, 3, 4, 5, 6, 7]),
            recipientID: nil,
            timestamp: 42,
            payload: Data("payload".utf8),
            signature: nil,
            ttl: 7
        )
        let signedPacket = try #require(service.signPacket(packet), "Expected signed packet")

        #expect(service.verifyPacketSignature(signedPacket, publicKey: signingPublicKey))
        #expect(!service.verifyPacketSignature(packet, publicKey: signingPublicKey))

        var tampered = signedPacket
        tampered.signature = Data(repeating: 0xFF, count: 64)
        #expect(!service.verifyPacketSignature(tampered, publicKey: signingPublicKey))
    }

    @Test("Signatures from iOS 1.8.1 and from 2.0.0–2.1.0 both verify")
    func packetSignaturesFromBothPaddingRulesVerify() throws {
        let service = makeNoiseService()
        // Test key (seed 0x42…) and a 600-byte public message, as in SigningPreimageTests.
        let publicKey = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x42, count: 32))
            .publicKey.rawRepresentation
        var payload = Data()
        var block = Data("bitchat-f1".utf8)
        while payload.count < 578 {
            block = Data(SHA256.hash(data: block))
            payload.append(block)
        }
        var packet = BitchatPacket(type: 0x02, senderID: Data(repeating: 0xAB, count: 8), recipientID: nil,
                                   timestamp: 1_764_460_800_000, payload: payload.prefix(578),
                                   signature: nil, ttl: 7)
        for signature in [
            "KWktSMU5TUSvAQOM1tOcWXR5Piu3X2DuAHIiAN6gmykpAfMYG9XyPwcQhcvTp4wiYvIA0k7jWoouYYZ1zqRYAA==", // 1.8.1
            "0sI07qzyyMakZIQCgvlYNUvVQwmbqEXp7goAg6FbH3vmVb6Stah3I9TRjwkcS3crLOfT5nFWJK8nhVqs8v/1BA==" // 2.0.0–2.1.0
        ] {
            packet.signature = Data(base64Encoded: signature)
            #expect(service.verifyPacketSignature(packet, publicKey: publicKey))
        }
    }

    @Test("Foreign DEFLATE compressed packet signature verifies through NoiseEncryptionService")
    func foreignCompressedPacketSignatureVerifiesThroughNoiseService() throws {
        let service = makeNoiseService()
        let signingKey = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x42, count: 32))
        let payload = Data(String(repeating: "foreign encoder public message across mesh hops. ", count: 5).utf8)

        // Raw DEFLATE stored block stands in for a non-Apple DEFLATE encoder.
        var stored = Data([0x01])
        let len = UInt16(payload.count)
        let nlen = ~len
        stored.append(contentsOf: [UInt8(len & 0xFF), UInt8(len >> 8), UInt8(nlen & 0xFF), UInt8(nlen >> 8)])
        stored.append(payload)

        func buildFrame(ttl: UInt8, signature: Data?) -> Data {
            var frame = Data([1, MessageType.message.rawValue, ttl])
            var tsBE = UInt64(1_764_460_800_000).bigEndian
            withUnsafeBytes(of: &tsBE) { frame.append($0.bindMemory(to: UInt8.self)) }
            var flags = BinaryProtocol.Flags.isCompressed
            if signature != nil { flags |= BinaryProtocol.Flags.hasSignature }
            frame.append(flags)
            var lenBE = UInt16(2 + stored.count).bigEndian
            withUnsafeBytes(of: &lenBE) { frame.append($0.bindMemory(to: UInt8.self)) }
            frame.append(Data(repeating: 0xAB, count: BinaryProtocol.senderIDSize))
            var origBE = UInt16(payload.count).bigEndian
            withUnsafeBytes(of: &origBE) { frame.append($0.bindMemory(to: UInt8.self)) }
            frame.append(stored)
            if let signature { frame.append(signature) }
            return frame
        }

        let unsigned = buildFrame(ttl: 0, signature: nil)
        let targetBlock = [256, 512, 1024, 2048].first { unsigned.count + 16 <= $0 } ?? unsigned.count
        var preimage = unsigned
        let padLen = targetBlock - unsigned.count
        if padLen > 0 && padLen <= 255 {
            preimage.append(contentsOf: repeatElement(UInt8(padLen), count: padLen))
        }
        let signature = try signingKey.signature(for: preimage)

        let decoded = try #require(BinaryProtocol.decode(buildFrame(ttl: 7, signature: signature)))
        #expect(service.verifyPacketSignature(decoded, publicKey: signingKey.publicKey.rawRepresentation))

        var relayed = decoded
        relayed.ttl = 6
        let relayedWire = try #require(relayed.toBinaryData(padding: true))
        let relayedDecoded = try #require(BinaryProtocol.decode(relayedWire))
        #expect(service.verifyPacketSignature(relayedDecoded, publicKey: signingKey.publicKey.rawRepresentation))
    }

    @Test("Service-level handshake, encryption, and fingerprint lifecycle work")
    func handshakeEncryptionAndFingerprintLifecycle() async throws {
        let alice = makeNoiseService()
        let bob = makeNoiseService()
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let bobPeerID = PeerID(publicKey: bob.getStaticPublicKeyData())
        let recorder = AuthenticationRecorder()

        #expect(alice.onPeerAuthenticated == nil)
        #expect(bob.onPeerAuthenticatedWithGeneration == nil)
        alice.addOnPeerAuthenticatedHandler(recorder.record(peerID:fingerprint:))
        bob.onPeerAuthenticated = recorder.record(peerID:fingerprint:)
        bob.onPeerAuthenticatedWithGeneration = recorder.record(
            peerID:fingerprint:sessionGeneration:
        )

        try establishSessions(alice: alice, bob: bob)

        let authenticated = await TestHelpers.waitUntil({ recorder.count >= 2 }, timeout: TestConstants.settleTimeout)
        #expect(authenticated)
        let generationAuthenticated = await TestHelpers.waitUntil(
            { recorder.generationCount >= 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(generationAuthenticated)
        #expect(alice.hasEstablishedSession(with: bobPeerID))
        #expect(bob.hasEstablishedSession(with: alicePeerID))
        #expect(alice.hasSession(with: bobPeerID))
        #expect(bob.hasSession(with: alicePeerID))
        #expect(alice.getPeerPublicKeyData(bobPeerID)?.count == 32)
        #expect(bob.getPeerPublicKeyData(alicePeerID)?.count == 32)
        #expect(alice.getPeerFingerprint(bobPeerID) != nil)
        #expect(bob.getPeerFingerprint(alicePeerID) != nil)
        #expect(recorder.generation(for: alicePeerID) == bob.sessionGeneration(for: alicePeerID))

        let plaintext = Data("secret payload".utf8)
        let ciphertext = try alice.encrypt(plaintext, for: bobPeerID)
        let decrypted = try bob.decrypt(ciphertext, from: alicePeerID)
        #expect(decrypted == plaintext)

        alice.clearSession(for: bobPeerID)
        #expect(!alice.hasSession(with: bobPeerID))
        #expect(alice.getPeerFingerprint(bobPeerID) == nil)

        bob.clearEphemeralStateForPanic()
        #expect(!bob.hasSession(with: alicePeerID))
        #expect(bob.getPeerFingerprint(alicePeerID) == nil)
    }

    @Test("Handshake rejects a claimed peer ID that does not match the authenticated static key")
    func handshakeRejectsClaimedPeerIDStaticKeyMismatch() async throws {
        let receiver = makeNoiseService()
        let claimedAlice = makeNoiseService()
        let mallory = makeNoiseService()
        let receiverPeerID = PeerID(publicKey: receiver.getStaticPublicKeyData())
        let claimedAlicePeerID = PeerID(publicKey: claimedAlice.getStaticPublicKeyData())
        let recorder = AuthenticationRecorder()
        receiver.addOnPeerAuthenticatedHandler(recorder.record(peerID:fingerprint:))

        let message1 = try mallory.initiateHandshake(with: receiverPeerID)
        let message2 = try #require(
            try receiver.processHandshakeMessage(from: claimedAlicePeerID, message: message1)
        )
        let message3 = try #require(
            try mallory.processHandshakeMessage(from: receiverPeerID, message: message2)
        )

        do {
            _ = try receiver.processHandshakeMessage(from: claimedAlicePeerID, message: message3)
            Issue.record("Expected the authenticated Mallory key to be rejected for Alice's peer ID")
        } catch let error as NoiseSessionError {
            #expect(error == .peerIdentityMismatch)
        } catch {
            Issue.record("Unexpected mismatch error: \(error)")
        }

        #expect(!receiver.hasSession(with: claimedAlicePeerID))
        let emittedAuthentication = await TestHelpers.waitUntil(
            { recorder.count > 0 },
            timeout: TestConstants.negativeWaitWindow
        )
        #expect(!emittedAuthentication)
    }

    @Test("Failed forged reconnect restores the established peer session")
    func forgedReconnectRestoresEstablishedSession() async throws {
        let alice = makeNoiseService()
        let receiver = makeNoiseService()
        let mallory = makeNoiseService()
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let receiverPeerID = PeerID(publicKey: receiver.getStaticPublicKeyData())
        let recorder = AuthenticationRecorder()
        receiver.addOnPeerAuthenticatedHandler(recorder.record(peerID:fingerprint:))

        try establishSessions(alice: alice, bob: receiver)
        let initialAuthentication = await TestHelpers.waitUntil(
            { recorder.count == 1 },
            timeout: TestConstants.longTimeout
        )
        #expect(initialAuthentication)

        let before = try alice.encrypt(Data("before".utf8), for: receiverPeerID)
        #expect(try receiver.decrypt(before, from: alicePeerID) == Data("before".utf8))

        let forgedMessage1 = try mallory.initiateHandshake(with: receiverPeerID)
        let forgedMessage2 = try #require(
            try receiver.processHandshakeMessage(from: alicePeerID, message: forgedMessage1)
        )
        // Outbound/session-generation APIs fail closed while the old
        // transport is retained solely for receive and bounded rollback.
        #expect(!receiver.hasEstablishedSession(with: alicePeerID))
        let forgedMessage3 = try #require(
            try mallory.processHandshakeMessage(from: receiverPeerID, message: forgedMessage2)
        )

        do {
            _ = try receiver.processHandshakeMessage(from: alicePeerID, message: forgedMessage3)
            Issue.record("Expected forged reconnect to fail peer binding")
        } catch let error as NoiseSessionError {
            #expect(error == .peerIdentityMismatch)
        } catch {
            Issue.record("Unexpected reconnect error: \(error)")
        }

        #expect(receiver.hasEstablishedSession(with: alicePeerID))
        let after = try alice.encrypt(Data("after".utf8), for: receiverPeerID)
        #expect(try receiver.decrypt(after, from: alicePeerID) == Data("after".utf8))
        let emittedReplacementAuthentication = await TestHelpers.waitUntil(
            { recorder.count > 1 },
            timeout: TestConstants.negativeWaitWindow
        )
        #expect(!emittedReplacementAuthentication)
    }

    @Test("Valid ordinary rehandshake atomically replaces the established session")
    func validOrdinaryRehandshakeReplacesEstablishedSession() throws {
        let alice = makeNoiseService()
        let receiver = makeNoiseService()
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let receiverPeerID = PeerID(publicKey: receiver.getStaticPublicKeyData())

        try establishSessions(alice: alice, bob: receiver)
        alice.clearSession(for: receiverPeerID)

        let message1 = try alice.initiateHandshake(with: receiverPeerID)
        let message2 = try #require(
            try receiver.processHandshakeMessage(from: alicePeerID, message: message1)
        )
        #expect(!receiver.hasEstablishedSession(with: alicePeerID))
        let message3 = try #require(
            try alice.processHandshakeMessage(from: receiverPeerID, message: message2)
        )
        _ = try receiver.processHandshakeMessage(from: alicePeerID, message: message3)

        #expect(alice.hasEstablishedSession(with: receiverPeerID))
        #expect(receiver.hasEstablishedSession(with: alicePeerID))
        let ciphertext = try alice.encrypt(Data("new session".utf8), for: receiverPeerID)
        #expect(try receiver.decrypt(ciphertext, from: alicePeerID) == Data("new session".utf8))
    }

    @Test("Automatic rekey exposes and completes its exact handshake bytes")
    func automaticRekeyHandshakeIsNotStranded() throws {
        let alice = makeNoiseService()
        let bob = makeNoiseService()
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let bobPeerID = PeerID(publicKey: bob.getStaticPublicKeyData())
        try establishSessions(alice: alice, bob: bob)
        let originalGeneration = try #require(alice.sessionGeneration(for: bobPeerID))
        var leaseRan = false
        let leased = alice.withCurrentSessionGeneration(
            for: bobPeerID,
            expected: originalGeneration
        ) {
            leaseRan = true
            return true
        }
        #expect(leased == true)
        #expect(leaseRan)

        var emittedPeerID: PeerID?
        var emittedInitiation: NoiseHandshakeInitiation?
        alice.onRekeyHandshakeReady = { peerID, initiation in
            emittedPeerID = peerID
            emittedInitiation = initiation
        }
        try alice._test_initiateAutomaticRekey(for: bobPeerID)

        #expect(emittedPeerID == bobPeerID)
        #expect(alice.sessionGeneration(for: bobPeerID) == nil)
        leaseRan = false
        let staleLease = alice.withCurrentSessionGeneration(
            for: bobPeerID,
            expected: originalGeneration
        ) {
            leaseRan = true
            return true
        }
        #expect(staleLease == nil)
        #expect(!leaseRan)
        let initiation = try #require(emittedInitiation)
        let message1 = try #require(
            alice.claimHandshakeInitiation(initiation, for: bobPeerID)
        )
        #expect(!message1.isEmpty)
        #expect(alice.hasSession(with: bobPeerID))
        #expect(!alice.hasEstablishedSession(with: bobPeerID))

        let message2 = try #require(
            try bob.processHandshakeMessage(from: alicePeerID, message: message1)
        )
        let message3 = try #require(
            try alice.processHandshakeMessage(from: bobPeerID, message: message2)
        )
        _ = try bob.processHandshakeMessage(from: alicePeerID, message: message3)

        #expect(alice.hasEstablishedSession(with: bobPeerID))
        #expect(bob.hasEstablishedSession(with: alicePeerID))
        #expect(alice.sessionGeneration(for: bobPeerID) != originalGeneration)
    }

    @Test("Large private-file payloads use the bounded Noise extension")
    func largePrivateFileNoiseRoundTrip() throws {
        let alice = makeNoiseService()
        let bob = makeNoiseService()
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let bobPeerID = PeerID(publicKey: bob.getStaticPublicKeyData())
        try establishSessions(alice: alice, bob: bob)

        let content = Data("%PDF-1.7\n".utf8) + Data(repeating: 0x51, count: 96 * 1024)
        let file = BitchatFilePacket(
            fileName: "large-private.pdf",
            fileSize: UInt64(content.count),
            mimeType: "application/pdf",
            content: content
        )
        let typedPayload = try #require(BLENoisePayloadFactory.privateFile(file))
        #expect(typedPayload.count > NoiseSecurityConstants.maxMessageSize)
        #expect(typedPayload.first == NoisePayloadType.privateFile.rawValue)
        #expect(
            typedPayload.count <= NoiseSecurityConstants.maxPrivateFilePlaintextSize,
            "typedBytes=\(typedPayload.count) limit=\(NoiseSecurityConstants.maxPrivateFilePlaintextSize)"
        )

        do {
            _ = try alice.encrypt(typedPayload, for: bobPeerID)
            Issue.record("Ordinary Noise payload path must retain its 64 KiB ceiling")
        } catch NoiseSecurityError.messageTooLarge {
            // Expected: only the purpose-specific private-file API may extend it.
        }

        let ciphertext: Data
        do {
            ciphertext = try alice.encryptPrivateFilePayload(typedPayload, for: bobPeerID)
        } catch {
            Issue.record("Private-file encryption failed: \(error)")
            return
        }
        let decrypted: Data
        do {
            decrypted = try bob.decrypt(ciphertext, from: alicePeerID)
        } catch {
            Issue.record("Private-file decryption failed: \(error); ciphertextBytes=\(ciphertext.count)")
            return
        }

        #expect(ciphertext.range(of: content) == nil)
        #expect(decrypted == typedPayload)
    }

    @Test("Concurrent BLE starts preserve one ordinary attempt")
    func duplicateHandshakeIfNeededPreservesFirstAttempt() throws {
        let alice = makeNoiseService()
        let bob = makeNoiseService()
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let bobPeerID = PeerID(publicKey: bob.getStaticPublicKeyData())
        let starts = HandshakeInitiationRecorder()

        DispatchQueue.concurrentPerform(iterations: 20) { _ in
            do {
                starts.record(
                    try alice.initiateHandshakeIfNeeded(with: bobPeerID)
                )
            } catch {
                starts.record(error: error)
            }
        }

        #expect(starts.errorCount == 0)
        let attempt = try #require(starts.initiations.first)
        #expect(starts.initiations.count == 1)
        let message1 = try #require(
            alice.claimHandshakeInitiation(attempt, for: bobPeerID)
        )
        let message2 = try #require(
            try bob.processHandshakeMessage(from: alicePeerID, message: message1)
        )
        let message3 = try #require(
            try alice.processHandshakeMessage(from: bobPeerID, message: message2)
        )
        _ = try bob.processHandshakeMessage(from: alicePeerID, message: message3)

        let ciphertext = try alice.encrypt(
            Data("one atomic start".utf8),
            for: bobPeerID
        )
        #expect(
            try bob.decrypt(ciphertext, from: alicePeerID)
                == Data("one atomic start".utf8)
        )
    }

    @Test("Restarted peer establishes against a retained ordinary session")
    func restartedPeerCompletesRetainedRemoteRehandshake() throws {
        let aliceKeychain = MockKeychain()
        let alice = makeNoiseService(keychain: aliceKeychain)
        let bob = makeNoiseService()
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let bobPeerID = PeerID(publicKey: bob.getStaticPublicKeyData())
        try establishSessions(alice: alice, bob: bob)

        let restartedAlice = makeNoiseService(keychain: aliceKeychain)
        let attempt = try #require(
            try restartedAlice.initiateHandshakeIfNeeded(with: bobPeerID)
        )
        #expect(
            try restartedAlice.initiateHandshakeIfNeeded(with: bobPeerID)
                == nil
        )
        let message1 = try #require(
            restartedAlice.claimHandshakeInitiation(
                attempt,
                for: bobPeerID
            )
        )
        let message2 = try #require(
            try bob.processHandshakeMessage(from: alicePeerID, message: message1)
        )
        let message3 = try #require(
            try restartedAlice.processHandshakeMessage(
                from: bobPeerID,
                message: message2
            )
        )
        _ = try bob.processHandshakeMessage(from: alicePeerID, message: message3)

        let forward = try restartedAlice.encrypt(
            Data("after restart".utf8),
            for: bobPeerID
        )
        #expect(
            try bob.decrypt(forward, from: alicePeerID)
                == Data("after restart".utf8)
        )
    }

    @Test("Crossed ordinary initiations choose one deterministic initiator")
    func crossedOrdinaryInitiationsResolveDeterministically() throws {
        let endpoints = orderedServices()
        let lowerAttempt = try #require(
            try endpoints.lower.initiateHandshakeIfNeeded(
                with: endpoints.higherPeerID
            )
        )
        let higherAttempt = try #require(
            try endpoints.higher.initiateHandshakeIfNeeded(
                with: endpoints.lowerPeerID
            )
        )
        let lowerMessage1 = try #require(
            endpoints.lower.claimHandshakeInitiation(
                lowerAttempt,
                for: endpoints.higherPeerID
            )
        )
        let higherMessage1 = try #require(
            endpoints.higher.claimHandshakeInitiation(
                higherAttempt,
                for: endpoints.lowerPeerID
            )
        )

        #expect(
            try endpoints.lower.processHandshakeMessage(
                from: endpoints.higherPeerID,
                message: higherMessage1
            ) == nil
        )
        let message2 = try #require(
            try endpoints.higher.processHandshakeMessage(
                from: endpoints.lowerPeerID,
                message: lowerMessage1
            )
        )
        let message3 = try #require(
            try endpoints.lower.processHandshakeMessage(
                from: endpoints.higherPeerID,
                message: message2
            )
        )
        _ = try endpoints.higher.processHandshakeMessage(
            from: endpoints.lowerPeerID,
            message: message3
        )

        let ciphertext = try endpoints.lower.encrypt(
            Data("crossed".utf8),
            for: endpoints.higherPeerID
        )
        #expect(
            try endpoints.higher.decrypt(
                ciphertext,
                from: endpoints.lowerPeerID
            ) == Data("crossed".utf8)
        )
    }

    @Test("Delayed losing message one cannot replace the fresh winner")
    func delayedCrossedInitiationIsSuppressed() throws {
        let endpoints = orderedServices()
        let lowerAttempt = try #require(
            try endpoints.lower.initiateHandshakeIfNeeded(
                with: endpoints.higherPeerID
            )
        )
        let higherAttempt = try #require(
            try endpoints.higher.initiateHandshakeIfNeeded(
                with: endpoints.lowerPeerID
            )
        )
        let lowerMessage1 = try #require(
            endpoints.lower.claimHandshakeInitiation(
                lowerAttempt,
                for: endpoints.higherPeerID
            )
        )
        let delayedHigherMessage1 = try #require(
            endpoints.higher.claimHandshakeInitiation(
                higherAttempt,
                for: endpoints.lowerPeerID
            )
        )

        let message2 = try #require(
            try endpoints.higher.processHandshakeMessage(
                from: endpoints.lowerPeerID,
                message: lowerMessage1
            )
        )
        let message3 = try #require(
            try endpoints.lower.processHandshakeMessage(
                from: endpoints.higherPeerID,
                message: message2
            )
        )
        #expect(
            try endpoints.lower.processHandshakeMessage(
                from: endpoints.higherPeerID,
                message: delayedHigherMessage1
            ) == nil
        )
        _ = try endpoints.higher.processHandshakeMessage(
            from: endpoints.lowerPeerID,
            message: message3
        )

        let ciphertext = try endpoints.higher.encrypt(
            Data("winner intact".utf8),
            for: endpoints.lowerPeerID
        )
        #expect(
            try endpoints.lower.decrypt(
                ciphertext,
                from: endpoints.higherPeerID
            ) == Data("winner intact".utf8)
        )
    }

    @Test("Automatic rekey token dies if an inbound initiation wins first")
    func automaticRekeyClaimsOnlyAtTransportHandoff() throws {
        let endpoints = orderedServices()
        try establishSessions(
            alice: endpoints.lower,
            bob: endpoints.higher
        )

        var preparedRekey: NoiseHandshakeInitiation?
        endpoints.higher.onRekeyHandshakeReady = { _, initiation in
            preparedRekey = initiation
        }
        try endpoints.higher._test_initiateAutomaticRekey(
            for: endpoints.lowerPeerID
        )
        let staleRekey = try #require(preparedRekey)

        let winningAttempt = try endpoints.lower.initiateReconnectHandshake(
            with: endpoints.higherPeerID
        )
        let winningMessage1 = try #require(
            endpoints.lower.claimHandshakeInitiation(
                winningAttempt,
                for: endpoints.higherPeerID
            )
        )
        let message2 = try #require(
            try endpoints.higher.processHandshakeMessage(
                from: endpoints.lowerPeerID,
                message: winningMessage1
            )
        )
        #expect(
            endpoints.higher.claimHandshakeInitiation(
                staleRekey,
                for: endpoints.lowerPeerID
            ) == nil
        )
        let message3 = try #require(
            try endpoints.lower.processHandshakeMessage(
                from: endpoints.higherPeerID,
                message: message2
            )
        )
        _ = try endpoints.higher.processHandshakeMessage(
            from: endpoints.lowerPeerID,
            message: message3
        )
        #expect(
            endpoints.higher.hasEstablishedSession(
                with: endpoints.lowerPeerID
            )
        )
    }

    @Test("Ordinary timeout produces exactly one bounded retry")
    func ordinaryInitiationTimeoutIsBounded() async throws {
        let service = makeNoiseService()
        let peerID = PeerID(str: "1021324354657687")
        let recorder = HandshakeStartRecorder()
        service.onHandshakeRecoveryRequired = { [weak service] request in
            guard let service else { return }
            do {
                let payload = try claimPreparedRecoveryPayload(
                    service,
                    request: request
                )
                recorder.recordTimeout()
                recorder.record(message: payload)
            } catch {
                recorder.record(error: error)
            }
        }

        let first = try #require(
            try service.initiateHandshakeIfNeeded(
                with: peerID,
                retryOnTimeout: true
            )
        )
        #expect(
            service.claimHandshakeInitiation(first, for: peerID) != nil
        )
        // The unanswered attempt expires and hands over its one retry. The
        // recovery callback is dispatched, so wait for it to claim the retry.
        #expect(service._test_fireOrdinaryInitiatorTimeout(for: peerID))
        let retried = await TestHelpers.waitUntil(
            { recorder.messages.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(retried)
        // The retry expires too, and must not mint another. A request is
        // recorded before its callback is dispatched; with nothing left to
        // answer it, one minted here would stay on record.
        service.onHandshakeRecoveryRequired = nil
        #expect(service._test_fireOrdinaryInitiatorTimeout(for: peerID))
        #expect(!service.hasSession(with: peerID))
        #expect(!service._test_hasPendingHandshakeRecovery(for: peerID))
        #expect(recorder.timeoutCount == 1)
        #expect(recorder.errorCount == 0)
    }

    @Test("Claim gives an attempt a full on-wire timeout window")
    func handshakeClaimRearmsDeadline() async throws {
        let timeoutInterval: TimeInterval = 1
        // test-timing-ok: the real deadline is what this test measures, and
        // it is where the initiator timer is seen to fire unprompted. Every
        // other test expires it by hook, which would still pass if the timer
        // were never scheduled.
        let service = NoiseEncryptionService(keychain: MockKeychain(), ordinaryHandshakeTimeout: timeoutInterval)
        let peerID = PeerID(str: "1021324354657687")
        let recorder = HandshakeStartRecorder()
        service.onHandshakeRecoveryRequired = { [weak service] request in
            let firedAt = DispatchTime.now().uptimeNanoseconds
            service?.cancelHandshakeRecovery(request)
            recorder.recordTimeout(at: firedAt)
        }

        let attempt = try #require(
            try service.initiateHandshakeIfNeeded(
                with: peerID,
                retryOnTimeout: true
            )
        )
        try? await Task.sleep(nanoseconds: 500_000_000)
        let claimedAt = DispatchTime.now().uptimeNanoseconds
        let claimed = service.claimHandshakeInitiation(attempt, for: peerID)
        // A stall that outlasts the first deadline leaves nothing to claim.
        // Such a run shows that the timer fires and nothing about re-arming,
        // so it is inconclusive below instead of red.
        let outrunByFirstDeadline =
            claimed == nil && !service.hasSession(with: peerID)

        let expired = await TestHelpers.waitUntil(
            { recorder.timeoutCount == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(expired)
        #expect(!service.hasSession(with: peerID))
        #expect(recorder.timeoutCount == 1)
        guard !outrunByFirstDeadline else { return }

        #expect(claimed == attempt.payload)
        let firedAt = try #require(recorder.firstTimeoutUptimeNanoseconds)
        try #require(firedAt >= claimedAt)
        let elapsed = TimeInterval(firedAt - claimedAt) / 1_000_000_000
        // A non-rearmed deadline would fire roughly 0.5 seconds after the
        // claim. Measure on the timeout queue instead of relying on a task to
        // resume inside a narrow pre-deadline window under parallel CI load.
        #expect(elapsed >= timeoutInterval * 0.75)
    }

    @Test("Duplicate spoofed message one cannot extend rollback or repause during cooldown")
    func pacedMessageOneCannotHoldOutboundPaused() async throws {
        let alice = makeNoiseService()
        let bob = makeNoiseService()
        let mallory = makeNoiseService()
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let bobPeerID = PeerID(publicKey: bob.getStaticPublicKeyData())
        let recovery = HandshakeStartRecorder()
        bob.onHandshakeRecoveryRequired = { [weak bob] request in
            bob?.cancelHandshakeRecovery(request)
            recovery.recordTimeout()
        }
        try establishSessions(alice: alice, bob: bob)

        let spoofedMessage1 = try mallory.initiateHandshake(with: bobPeerID)
        _ = try #require(
            try bob.processHandshakeMessage(
                from: alicePeerID,
                message: spoofedMessage1
            )
        )
        let rollbackDeadline = try #require(
            bob._test_ordinaryResponderDeadline(for: alicePeerID)
        )
        // The duplicate replaces the incomplete responder but must keep the
        // rollback deadline the first one set.
        _ = try #require(
            try bob.processHandshakeMessage(
                from: alicePeerID,
                message: spoofedMessage1
            )
        )
        #expect(
            bob._test_ordinaryResponderDeadline(for: alicePeerID)
                == rollbackDeadline
        )

        #expect(bob._test_fireOrdinaryResponderTimeout(for: alicePeerID))
        #expect(bob.hasEstablishedSession(with: alicePeerID))
        let callbackArrived = await TestHelpers.waitUntil(
            { recovery.timeoutCount == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(callbackArrived)

        // Still inside cooldown: the same unauthenticated initiation is
        // coalesced without removing the restored outbound generation.
        #expect(
            try bob.processHandshakeMessage(
                from: alicePeerID,
                message: spoofedMessage1
            ) == nil
        )
        #expect(bob.hasEstablishedSession(with: alicePeerID))
        let ciphertext = try alice.encrypt(
            Data("not repaused".utf8),
            for: bobPeerID
        )
        #expect(
            try bob.decrypt(ciphertext, from: alicePeerID)
                == Data("not repaused".utf8)
        )
        let timedOut = await TestHelpers.waitUntil({ recovery.timeoutCount == 1 })
        #expect(timedOut)
    }

    @Test("Lost reconnect message three restores, retries, and keeps the session while the retry gets no answer")
    func lostReconnectCompletionGetsOneLocalRetry() async throws {
        let alice = makeNoiseService()
        let bob = makeNoiseService()
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let bobPeerID = PeerID(publicKey: bob.getStaticPublicKeyData())
        try establishSessions(alice: alice, bob: bob)
        alice.clearSession(for: bobPeerID)

        let recovery = HandshakeStartRecorder()
        bob.onHandshakeRecoveryRequired = { [weak bob] request in
            guard let bob else { return }
            do {
                recovery.recordTimeout()
                recovery.record(
                    message: try claimPreparedRecoveryPayload(
                        bob,
                        request: request
                    )
                )
            } catch {
                recovery.record(error: error)
            }
        }

        let message1 = try alice.initiateHandshake(with: bobPeerID)
        let message2 = try #require(
            try bob.processHandshakeMessage(from: alicePeerID, message: message1)
        )
        _ = try #require(
            try alice.processHandshakeMessage(from: bobPeerID, message: message2)
        )
        // Drop message 3. Bob restores its old receive-only transport and
        // initiates one bounded convergence retry; drop that message 1 too.
        #expect(bob._test_fireOrdinaryResponderTimeout(for: alicePeerID))
        let retryPrepared = await TestHelpers.waitUntil(
            { recovery.messages.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(retryPrepared)
        // The retry expires without an answer. Nothing told Bob which keys
        // Alice holds, so he goes back to the session he kept, and the next
        // attempt waits out the rollback cooldown: it is on record and not
        // yet delivered.
        bob.onHandshakeRecoveryRequired = nil
        #expect(bob._test_fireOrdinaryInitiatorTimeout(for: alicePeerID))
        #expect(bob.hasEstablishedSession(with: alicePeerID))
        #expect(bob._test_hasPendingHandshakeRecovery(for: alicePeerID))
        #expect(recovery.timeoutCount == 1)
        #expect(recovery.errorCount == 0)
    }

    @Test(
        "Rollback cooldown protects recovery initiator and survives establishment",
        arguments: [true, false]
    )
    func rollbackCooldownProtectsRecoveryInitiator(targetIsHigher: Bool) async throws {
        let (lower, lowerPeerID, higher, higherPeerID) = orderedServices()
        try establishSessions(alice: higher, bob: lower)
        let (target, targetPeerID, peer, peerID) = targetIsHigher
            ? (higher, higherPeerID, lower, lowerPeerID)
            : (lower, lowerPeerID, higher, higherPeerID)
        let recovery = HandshakeStartRecorder()
        target.onHandshakeRecoveryRequired = { recovery.record(request: $0) }

        let spoofedMessage1 = try makeNoiseService().initiateHandshake(with: targetPeerID)
        _ = try #require(try target.processHandshakeMessage(from: peerID, message: spoofedMessage1))
        #expect(target._test_fireOrdinaryResponderTimeout(for: peerID))
        try #require(
            await TestHelpers.waitUntil(
                { recovery.requests.count == 1 },
                timeout: TestConstants.settleTimeout
            )
        )
        let request = try #require(recovery.requests.first)
        #expect(try target.processHandshakeMessage(from: peerID, message: spoofedMessage1) == nil)
        let retryMessage1 = try #require(try claimPreparedRecoveryPayload(target, request: request))

        // Spoofed message 1 during recovery must neither clear cooldown nor yield the higher peer.
        #expect(try target.processHandshakeMessage(from: peerID, message: spoofedMessage1) == nil)

        let msg2 = try #require(try peer.processHandshakeMessage(from: targetPeerID, message: retryMessage1))
        let msg3 = try #require(try target.processHandshakeMessage(from: peerID, message: msg2))
        _ = try peer.processHandshakeMessage(from: targetPeerID, message: msg3)

        let ciphertext = try peer.encrypt(Data("recovery survived".utf8), for: targetPeerID)
        #expect(try target.decrypt(ciphertext, from: peerID) == Data("recovery survived".utf8))

        // The original rollback cooldown must still drop fresh spoofed initiations
        // without arming deferred completion-grace recovery on the lower peer.
        #expect(try target.processHandshakeMessage(from: peerID, message: spoofedMessage1) == nil)
        target._test_fireSuppressedInitiationRecovery(for: peerID)
        #expect(!target._test_hasPendingHandshakeRecovery(for: peerID))
        #expect(target.hasEstablishedSession(with: peerID))
    }

    @Test("Simultaneous start by a session-less lower peer during recovery waits for the delayed retry")
    func simultaneousSessionlessLowerPeerStartDuringRecoveryConvergesOnRetry() async throws {
        let (lower, lowerPeerID, higher, higherPeerID) = orderedServices()
        try establishSessions(alice: higher, bob: lower)
        let recovery = HandshakeStartRecorder()
        let lowerRecovery = HandshakeStartRecorder()
        higher.onHandshakeRecoveryRequired = { recovery.record(request: $0) }
        lower.onHandshakeRecoveryRequired = { lowerRecovery.record(request: $0) }

        let spoofedMessage1 = try makeNoiseService().initiateHandshake(with: higherPeerID)
        _ = try #require(try higher.processHandshakeMessage(from: lowerPeerID, message: spoofedMessage1))
        #expect(higher._test_fireOrdinaryResponderTimeout(for: lowerPeerID))
        try #require(
            await TestHelpers.waitUntil(
                { recovery.requests.count == 1 },
                timeout: TestConstants.settleTimeout
            )
        )
        let firstRequest = try #require(recovery.requests.first)
        let higherMessage1 = try #require(try claimPreparedRecoveryPayload(higher, request: firstRequest))
        #expect(!higher.hasEstablishedSession(with: lowerPeerID))

        // Session-less lower peer starts via the BLE retryOnTimeout path: both drop each other's message 1.
        lower.clearSession(for: higherPeerID)
        let lowerAttempt = try #require(try lower.initiateHandshakeIfNeeded(with: higherPeerID, retryOnTimeout: true))
        let lowerMessage1 = try #require(lower.claimHandshakeInitiation(lowerAttempt, for: higherPeerID))
        #expect(try lower.processHandshakeMessage(from: higherPeerID, message: higherMessage1) == nil)
        #expect(try higher.processHandshakeMessage(from: lowerPeerID, message: lowerMessage1) == nil)

        // Both initiators time out (~10 s): higher restores its quarantined session and queues the delayed
        // retry, while lower's automatic retry is also dropped during cooldown and leaves lower idle (~20 s).
        #expect(higher._test_fireOrdinaryInitiatorTimeout(for: lowerPeerID))
        #expect(higher.hasEstablishedSession(with: lowerPeerID))
        #expect(recovery.requests.count == 1)
        #expect(higher._test_hasPendingHandshakeRecovery(for: lowerPeerID))

        #expect(lower._test_fireOrdinaryInitiatorTimeout(for: higherPeerID))
        try #require(
            await TestHelpers.waitUntil(
                { lowerRecovery.requests.count == 1 },
                timeout: TestConstants.settleTimeout
            )
        )
        let lowerRetryMessage1 = try #require(try claimPreparedRecoveryPayload(lower, request: lowerRecovery.requests[0]))
        #expect(try higher.processHandshakeMessage(from: lowerPeerID, message: lowerRetryMessage1) == nil)
        #expect(lower._test_fireOrdinaryInitiatorTimeout(for: higherPeerID))
        #expect(!lower.hasSession(with: higherPeerID))
        #expect(!lower._test_hasPendingHandshakeRecovery(for: higherPeerID))

        // Delayed recovery retry (~70 s) establishes a fresh session once lower is idle.
        #expect(higher._test_fireDelayedHandshakeRecovery(for: lowerPeerID))
        try #require(
            await TestHelpers.waitUntil(
                { recovery.requests.count == 2 },
                timeout: TestConstants.settleTimeout
            )
        )
        let retryMessage1 = try #require(try claimPreparedRecoveryPayload(higher, request: recovery.requests[1]))
        let msg2 = try #require(try lower.processHandshakeMessage(from: higherPeerID, message: retryMessage1))
        let msg3 = try #require(try higher.processHandshakeMessage(from: lowerPeerID, message: msg2))
        _ = try lower.processHandshakeMessage(from: higherPeerID, message: msg3)

        let payload = Data("delayed retry converged".utf8)
        let ciphertext = try higher.encrypt(payload, for: lowerPeerID)
        #expect(try lower.decrypt(ciphertext, from: higherPeerID) == payload)
        #expect(!higher._test_hasPendingHandshakeRecovery(for: lowerPeerID))
    }

    @Test("Simultaneous non-quarantined reconnect during rollback cooldown still converges")
    func simultaneousReconnectDuringRollbackCooldownConverges() throws {
        let (lower, lowerPeerID, higher, higherPeerID) = orderedServices()
        try establishSessions(alice: higher, bob: lower)
        let spoofedMessage1 = try makeNoiseService().initiateHandshake(with: higherPeerID)
        _ = try #require(try higher.processHandshakeMessage(from: lowerPeerID, message: spoofedMessage1))
        #expect(higher._test_fireOrdinaryResponderTimeout(for: lowerPeerID))

        let higherAttempt = try higher.initiateReconnectHandshake(with: lowerPeerID, retryOnTimeout: true)
        let lowerAttempt = try lower.initiateReconnectHandshake(with: higherPeerID, retryOnTimeout: true)
        let higherMessage1 = try #require(higher.claimHandshakeInitiation(higherAttempt, for: lowerPeerID))
        let lowerMessage1 = try #require(lower.claimHandshakeInitiation(lowerAttempt, for: higherPeerID))

        #expect(try lower.processHandshakeMessage(from: higherPeerID, message: higherMessage1) == nil)
        let msg2 = try #require(try higher.processHandshakeMessage(from: lowerPeerID, message: lowerMessage1))
        let msg3 = try #require(try lower.processHandshakeMessage(from: higherPeerID, message: msg2))
        _ = try higher.processHandshakeMessage(from: lowerPeerID, message: msg3)

        let payload = Data("simultaneous reconnect".utf8)
        let ciphertext = try lower.encrypt(payload, for: higherPeerID)
        #expect(try higher.decrypt(ciphertext, from: lowerPeerID) == payload)
    }

    @Test("Timed-out reconnect with pending recovery lets a restarted peer initiate immediately")
    func timedOutReconnectWithPendingRecoveryAllowsFreshInitiation() throws {
        let (lower, lowerPeerID, higher, higherPeerID) = orderedServices()
        try establishSessions(alice: higher, bob: lower)
        let spoofedMessage1 = try makeNoiseService().initiateHandshake(with: higherPeerID)
        _ = try #require(try higher.processHandshakeMessage(from: lowerPeerID, message: spoofedMessage1))
        #expect(higher._test_fireOrdinaryResponderTimeout(for: lowerPeerID))

        _ = try higher.initiateReconnectHandshake(with: lowerPeerID, retryOnTimeout: true)
        #expect(higher._test_fireOrdinaryInitiatorTimeout(for: lowerPeerID))
        #expect(!higher.hasSession(with: lowerPeerID))
        #expect(higher._test_hasPendingHandshakeRecovery(for: lowerPeerID))

        lower.clearSession(for: higherPeerID)
        let restartedMessage1 = try lower.initiateHandshake(with: higherPeerID)
        #expect(try higher.processHandshakeMessage(from: lowerPeerID, message: restartedMessage1) != nil)
    }

    @Test("Deterministic responder recovers once from an always-yield peer")
    func yieldedResponderRecoversFromLegacyDoubleYield() async throws {
        let endpoints = orderedServices()
        let modern = endpoints.higher
        let legacy = endpoints.lower
        let recovery = HandshakeStartRecorder()
        modern.onHandshakeRecoveryRequired = { request in
            // Preparing here would arm the retry before the test task can
            // forward message 1. Record the token so preparation and the
            // simulated on-wire exchange remain synchronous.
            recovery.recordTimeout()
            recovery.record(request: request)
        }

        let modernAttempt = try #require(
            try modern.initiateHandshakeIfNeeded(
                with: endpoints.lowerPeerID,
                retryOnTimeout: true
            )
        )
        let legacyAttempt = try #require(
            try legacy.initiateHandshakeIfNeeded(
                with: endpoints.higherPeerID
            )
        )
        let modernMessage1 = try #require(
            modern.claimHandshakeInitiation(
                modernAttempt,
                for: endpoints.lowerPeerID
            )
        )
        let legacyMessage1 = try #require(
            legacy.claimHandshakeInitiation(
                legacyAttempt,
                for: endpoints.higherPeerID
            )
        )

        let modernMessage2 = try #require(
            try modern.processHandshakeMessage(
                from: endpoints.lowerPeerID,
                message: legacyMessage1
            )
        )
        // Released peers yielded regardless of ID. Clearing their local
        // initiator reproduces that role choice without changing wire bytes.
        legacy.clearSession(for: endpoints.higherPeerID)
        let legacyMessage2 = try #require(
            try legacy.processHandshakeMessage(
                from: endpoints.higherPeerID,
                message: modernMessage1
            )
        )

        do {
            _ = try modern.processHandshakeMessage(
                from: endpoints.lowerPeerID,
                message: legacyMessage2
            )
            Issue.record("Expected the crossed responder message to fail")
        } catch is NoiseManagedHandshakeFailure {
            // The manager owns the single retry.
        } catch {
            Issue.record("Unexpected managed failure: \(error)")
        }
        // A released peer tore its responder down on this crossed message.
        // This build keeps waiting for message 3 instead, so clearing the
        // session reproduces the released behaviour without changing wire
        // bytes. This side did not own retry intent.
        #expect(
            try legacy.processHandshakeMessage(
                from: endpoints.higherPeerID,
                message: modernMessage2
            ) == nil
        )
        legacy.clearSession(for: endpoints.higherPeerID)

        let recoveryRequested = await TestHelpers.waitUntil(
            { recovery.requests.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(recoveryRequested)
        let recoveryRequest = try #require(recovery.requests.first)
        let retryMessage1 = try #require(
            try claimPreparedRecoveryPayload(
                modern,
                request: recoveryRequest
            )
        )
        let retryMessage2 = try #require(
            try legacy.processHandshakeMessage(
                from: endpoints.higherPeerID,
                message: retryMessage1
            )
        )
        let retryMessage3 = try #require(
            try modern.processHandshakeMessage(
                from: endpoints.lowerPeerID,
                message: retryMessage2
            )
        )
        _ = try legacy.processHandshakeMessage(
            from: endpoints.higherPeerID,
            message: retryMessage3
        )
        // Convergence leaves no handshake timer armed and no recovery
        // requested, so nothing remains that could spend a second one.
        #expect(
            !modern._test_fireOrdinaryInitiatorTimeout(
                for: endpoints.lowerPeerID
            )
        )
        #expect(
            !modern._test_fireOrdinaryResponderTimeout(
                for: endpoints.lowerPeerID
            )
        )
        #expect(
            !modern._test_hasPendingHandshakeRecovery(
                for: endpoints.lowerPeerID
            )
        )
        #expect(recovery.timeoutCount == 1)
        let ciphertext = try modern.encrypt(
            Data("legacy converged".utf8),
            for: endpoints.lowerPeerID
        )
        #expect(
            try legacy.decrypt(
                ciphertext,
                from: endpoints.higherPeerID
            ) == Data("legacy converged".utf8)
        )
    }

    @Test("Immediate legacy restart during completion grace converges once")
    func immediateLegacyRestartDuringCompletionGrace() async throws {
        // The grace period must still be open when the restart initiation
        // arrives below. A small value races the wall clock on a starved
        // runner, so the factory's is one no test run can outlive; the
        // recovery half is then fired explicitly instead of waiting out the
        // timer.
        let firstKeychain = MockKeychain()
        let secondKeychain = MockKeychain()
        let first = makeNoiseService(keychain: firstKeychain)
        let second = makeNoiseService(keychain: secondKeychain)
        let firstPeerID = PeerID(publicKey: first.getStaticPublicKeyData())
        let secondPeerID = PeerID(publicKey: second.getStaticPublicKeyData())

        let lower: NoiseEncryptionService
        let higher: NoiseEncryptionService
        let higherKeychain: MockKeychain
        let lowerPeerID: PeerID
        let higherPeerID: PeerID
        if firstPeerID < secondPeerID {
            lower = first
            lowerPeerID = firstPeerID
            higher = second
            higherKeychain = secondKeychain
            higherPeerID = secondPeerID
        } else {
            lower = second
            lowerPeerID = secondPeerID
            higher = first
            higherKeychain = firstKeychain
            higherPeerID = firstPeerID
        }
        try establishSessions(alice: lower, bob: higher)

        let restartedHigher = makeNoiseService(keychain: higherKeychain)
        let recovery = HandshakeStartRecorder()
        lower.onHandshakeRecoveryRequired = { [weak lower] request in
            guard let lower else { return }
            do {
                recovery.recordTimeout()
                recovery.record(
                    message: try claimPreparedRecoveryPayload(
                        lower,
                        request: request
                    )
                )
            } catch {
                recovery.record(error: error)
            }
        }

        let restartAttempt = try #require(
            try restartedHigher.initiateHandshakeIfNeeded(with: lowerPeerID)
        )
        let restartMessage1 = try #require(
            restartedHigher.claimHandshakeInitiation(
                restartAttempt,
                for: lowerPeerID
            )
        )
        #expect(
            try lower.processHandshakeMessage(
                from: higherPeerID,
                message: restartMessage1
            ) == nil
        )
        #expect(
            try lower.processHandshakeMessage(
                from: higherPeerID,
                message: restartMessage1
            ) == nil
        )
        #expect(lower.hasEstablishedSession(with: higherPeerID))

        lower._test_fireSuppressedInitiationRecovery(for: higherPeerID)
        let requested = await TestHelpers.waitUntil(
            { recovery.messages.count == 1 },
            timeout: TestConstants.longTimeout
        )
        #expect(requested)
        let retryMessage1 = try #require(recovery.messages.first)
        let retryMessage2 = try #require(
            try restartedHigher.processHandshakeMessage(
                from: lowerPeerID,
                message: retryMessage1
            )
        )
        let retryMessage3 = try #require(
            try lower.processHandshakeMessage(
                from: higherPeerID,
                message: retryMessage2
            )
        )
        _ = try restartedHigher.processHandshakeMessage(
            from: lowerPeerID,
            message: retryMessage3
        )
        let timedOut = await TestHelpers.waitUntil({ recovery.timeoutCount == 1 })
        #expect(timedOut)
        #expect(recovery.errorCount == 0)
        let ciphertext = try restartedHigher.encrypt(
            Data("restart converged".utf8),
            for: lowerPeerID
        )
        #expect(
            try lower.decrypt(ciphertext, from: higherPeerID)
                == Data("restart converged".utf8)
        )
    }

    @Test("Atomic reconnect retires old sending keys before message one")
    func atomicReconnectQueuesUntilOrdinaryHandshakeCompletes() throws {
        let alice = makeNoiseService()
        let bob = makeNoiseService()
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let bobPeerID = PeerID(publicKey: bob.getStaticPublicKeyData())

        try establishSessions(alice: alice, bob: bob)
        let oldCiphertext = try alice.encrypt(Data("old transport".utf8), for: bobPeerID)
        #expect(try bob.decrypt(oldCiphertext, from: alicePeerID) == Data("old transport".utf8))

        let initiation = try alice.initiateReconnectHandshake(with: bobPeerID)
        #expect(alice.hasSession(with: bobPeerID))
        #expect(!alice.hasEstablishedSession(with: bobPeerID))
        do {
            _ = try alice.encrypt(Data("must queue".utf8), for: bobPeerID)
            Issue.record("Expected encryption to wait for the reconnect")
        } catch NoiseEncryptionError.handshakeRequired {
            // Expected: BLE queues behind the ordinary handshaking session.
        } catch {
            Issue.record("Unexpected in-window encryption error: \(error)")
        }

        let message1 = try #require(
            alice.claimHandshakeInitiation(initiation, for: bobPeerID)
        )
        bob.clearSession(for: alicePeerID)
        let message2 = try #require(
            try bob.processHandshakeMessage(from: alicePeerID, message: message1)
        )
        let message3 = try #require(
            try alice.processHandshakeMessage(from: bobPeerID, message: message2)
        )
        _ = try bob.processHandshakeMessage(from: alicePeerID, message: message3)

        let fresh = try alice.encrypt(Data("fresh transport".utf8), for: bobPeerID)
        #expect(try bob.decrypt(fresh, from: alicePeerID) == Data("fresh transport".utf8))
    }

    @Test("Inbound reconnect quarantines old sending keys until identity proof")
    func inboundReconnectQuarantinesOldTransport() throws {
        let restarted = makeNoiseService()
        let retained = makeNoiseService()
        let restartedPeerID = PeerID(publicKey: restarted.getStaticPublicKeyData())
        let retainedPeerID = PeerID(publicKey: retained.getStaticPublicKeyData())

        try establishSessions(alice: restarted, bob: retained)
        let inFlightOldCiphertext = try restarted.encrypt(
            Data("old receive-only transport".utf8),
            for: retainedPeerID
        )
        restarted.clearSession(for: retainedPeerID)

        let message1 = try restarted.initiateHandshake(with: retainedPeerID)
        let message2 = try #require(
            try retained.processHandshakeMessage(
                from: restartedPeerID,
                message: message1
            )
        )
        #expect(!retained.hasEstablishedSession(with: restartedPeerID))
        #expect(
            try retained.decrypt(
                inFlightOldCiphertext,
                from: restartedPeerID
            ) == Data("old receive-only transport".utf8)
        )
        do {
            _ = try retained.encrypt(
                Data("must queue at responder".utf8),
                for: restartedPeerID
            )
            Issue.record("Expected quarantined responder encryption to wait")
        } catch NoiseEncryptionError.handshakeRequired {
            // Expected.
        } catch {
            Issue.record("Unexpected quarantine encryption error: \(error)")
        }

        let message3 = try #require(
            try restarted.processHandshakeMessage(
                from: retainedPeerID,
                message: message2
            )
        )
        _ = try retained.processHandshakeMessage(
            from: restartedPeerID,
            message: message3
        )

        let fresh = try retained.encrypt(
            Data("identity proved".utf8),
            for: restartedPeerID
        )
        #expect(
            try restarted.decrypt(fresh, from: retainedPeerID)
                == Data("identity proved".utf8)
        )
    }

    @Test("Malformed handshake bytes cannot tear down an established session")
    func establishedSessionIgnoresNonInitialHandshakeGarbage() throws {
        let alice = makeNoiseService()
        let bob = makeNoiseService()
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let bobPeerID = PeerID(publicKey: bob.getStaticPublicKeyData())
        try establishSessions(alice: alice, bob: bob)

        #expect(
            try bob.processHandshakeMessage(
                from: alicePeerID,
                message: Data(repeating: 0xA5, count: 31)
            ) == nil
        )
        #expect(bob.hasEstablishedSession(with: alicePeerID))
        let ciphertext = try alice.encrypt(
            Data("session survived".utf8),
            for: bobPeerID
        )
        #expect(
            try bob.decrypt(ciphertext, from: alicePeerID)
                == Data("session survived".utf8)
        )
    }

    @Test("Forged reconnect restores the quarantined transport")
    func forgedReconnectRestoresQuarantinedTransport() throws {
        let alice = makeNoiseService()
        let bob = makeNoiseService()
        let mallory = makeNoiseService()
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let bobPeerID = PeerID(publicKey: bob.getStaticPublicKeyData())

        try establishSessions(alice: alice, bob: bob)

        let forgedMessage1 = try mallory.initiateHandshake(with: bobPeerID)
        let forgedMessage2 = try #require(
            try bob.processHandshakeMessage(
                from: alicePeerID,
                message: forgedMessage1
            )
        )
        #expect(!bob.hasEstablishedSession(with: alicePeerID))
        let forgedMessage3 = try #require(
            try mallory.processHandshakeMessage(
                from: bobPeerID,
                message: forgedMessage2
            )
        )

        do {
            _ = try bob.processHandshakeMessage(
                from: alicePeerID,
                message: forgedMessage3
            )
            Issue.record("Expected forged static identity to be rejected")
        } catch NoiseSessionError.peerIdentityMismatch {
            // Expected; the manager restores the quarantined transport.
        } catch {
            Issue.record("Unexpected forged reconnect error: \(error)")
        }

        #expect(bob.hasEstablishedSession(with: alicePeerID))
        let oldTransport = try alice.encrypt(
            Data("rollback survived".utf8),
            for: bobPeerID
        )
        #expect(
            try bob.decrypt(oldTransport, from: alicePeerID)
                == Data("rollback survived".utf8)
        )
    }

    @Test("Lost reconnect completion restores the quarantined transport")
    func timedOutReconnectRestoresQuarantinedTransport() throws {
        let alice = makeNoiseService()
        let bob = makeNoiseService()
        let mallory = makeNoiseService()
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let bobPeerID = PeerID(publicKey: bob.getStaticPublicKeyData())

        try establishSessions(alice: alice, bob: bob)
        let forgedMessage1 = try mallory.initiateHandshake(with: bobPeerID)
        _ = try #require(
            try bob.processHandshakeMessage(
                from: alicePeerID,
                message: forgedMessage1
            )
        )
        #expect(!bob.hasEstablishedSession(with: alicePeerID))

        // Message 3 never arrives; the responder deadline expires.
        #expect(bob._test_fireOrdinaryResponderTimeout(for: alicePeerID))
        try #require(
            bob.hasEstablishedSession(with: alicePeerID),
            "Responder timeout should restore the quarantined transport"
        )
        let oldTransport = try alice.encrypt(
            Data("timeout rollback".utf8),
            for: bobPeerID
        )
        #expect(
            try bob.decrypt(oldTransport, from: alicePeerID)
                == Data("timeout rollback".utf8)
        )
    }

    @Test("Responder timeout expires an unanswered handshake unprompted")
    func ordinaryResponderTimeoutFiresOnItsOwn() async throws {
        let alice = makeNoiseService()
        // test-timing-ok: every other test expires the responder by hook,
        // which would still pass if the timer were never scheduled. Nothing
        // below has to happen before this deadline, so a stall only delays
        // the result.
        let bob = NoiseEncryptionService(keychain: MockKeychain(), ordinaryResponderHandshakeTimeout: 0.05)
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let bobPeerID = PeerID(publicKey: bob.getStaticPublicKeyData())

        let message1 = try alice.initiateHandshake(with: bobPeerID)
        _ = try #require(
            try bob.processHandshakeMessage(from: alicePeerID, message: message1)
        )

        let expired = await TestHelpers.waitUntil(
            { !bob.hasSession(with: alicePeerID) },
            timeout: TestConstants.settleTimeout
        )
        #expect(expired)
    }

    @Test("Failed reconnect authorization preserves the established transport")
    func failedReconnectAuthorizationPreservesSession() throws {
        let alice = makeNoiseService()
        let bob = makeNoiseService()
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let bobPeerID = PeerID(publicKey: bob.getStaticPublicKeyData())

        try establishSessions(alice: alice, bob: bob)
        // Starting the exchange consumed one local authorization for this
        // peer. Reading its answer is not charged to that budget.
        for _ in 1..<NoiseSecurityConstants.maxHandshakesPerMinute {
            do {
                _ = try alice.initiateHandshake(with: bobPeerID)
                Issue.record("Expected the established-session guard")
            } catch NoiseSessionError.alreadyEstablished {
                // Expected.
            }
        }

        do {
            _ = try alice.initiateReconnectHandshake(with: bobPeerID)
            Issue.record("Expected reconnect authorization to be rate limited")
        } catch NoiseSecurityError.rateLimitExceeded {
            // Expected before the working session moves.
        } catch {
            Issue.record("Unexpected reconnect authorization error: \(error)")
        }

        #expect(alice.hasEstablishedSession(with: bobPeerID))
        let ciphertext = try alice.encrypt(
            Data("still established".utf8),
            for: bobPeerID
        )
        #expect(
            try bob.decrypt(ciphertext, from: alicePeerID)
                == Data("still established".utf8)
        )
    }

    @Test("Encrypt without a session requests handshake and decrypt without session fails")
    func handshakeRequiredAndSessionNotEstablishedErrors() throws {
        let service = makeNoiseService()
        let peerID = PeerID(str: "1021324354657687")
        var requestedPeerID: PeerID?

        service.onHandshakeRequired = { requestedPeerID = $0 }

        do {
            _ = try service.encrypt(Data("hello".utf8), for: peerID)
            Issue.record("Expected handshakeRequired error")
        } catch NoiseEncryptionError.handshakeRequired {
            #expect(requestedPeerID == peerID)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        do {
            _ = try service.decrypt(Data("hello".utf8), from: peerID)
            Issue.record("Expected sessionNotEstablished error")
        } catch NoiseEncryptionError.sessionNotEstablished {
            // Expected
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("Clearing persistent identity removes saved keys")
    func clearPersistentIdentityRemovesSavedKeys() {
        let keychain = MockKeychain()
        let service = makeNoiseService(keychain: keychain)

        #expect(service.getStaticPublicKeyData().count == 32)
        #expect(service.getSigningPublicKeyData().count == 32)

        service.clearPersistentIdentity()

        if case .itemNotFound = keychain.getIdentityKeyWithResult(forKey: "noiseStaticKey") {
        } else {
            Issue.record("Expected noiseStaticKey to be removed")
        }

        if case .itemNotFound = keychain.getIdentityKeyWithResult(forKey: "ed25519SigningKey") {
        } else {
            Issue.record("Expected ed25519SigningKey to be removed")
        }
    }

    @Test("Responder completion state spans ordinary XX message three")
    func responderCompletionStateTracksOrdinaryHandshake() throws {
        let alice = makeNoiseService()
        let bob = makeNoiseService()
        let alicePeerID = PeerID(
            publicKey: alice.getStaticPublicKeyData()
        )
        let bobPeerID = PeerID(publicKey: bob.getStaticPublicKeyData())

        let message1 = try alice.initiateHandshake(with: bobPeerID)
        #expect(
            !bob.isAwaitingResponderHandshakeCompletion(with: alicePeerID)
        )

        let message2 = try #require(
            try bob.processHandshakeMessage(
                from: alicePeerID,
                message: message1
            )
        )
        #expect(
            bob.isAwaitingResponderHandshakeCompletion(with: alicePeerID)
        )

        let message3 = try #require(
            try alice.processHandshakeMessage(
                from: bobPeerID,
                message: message2
            )
        )
        #expect(
            bob.isAwaitingResponderHandshakeCompletion(with: alicePeerID)
        )

        _ = try bob.processHandshakeMessage(
            from: alicePeerID,
            message: message3
        )
        #expect(
            !bob.isAwaitingResponderHandshakeCompletion(with: alicePeerID)
        )
    }

    @Test("Transport readiness rejection spends no message budget")
    func transportReadinessRejectionSpendsNoMessageBudget() throws {
        let alice = makeNoiseService()
        let bob = makeNoiseService()
        let alicePeerID = PeerID(
            publicKey: alice.getStaticPublicKeyData()
        )
        let bobPeerID = PeerID(publicKey: bob.getStaticPublicKeyData())
        try establishSessions(alice: alice, bob: bob)
        let plaintext = Data([
            NoisePayloadType.privateMessage.rawValue,
            0xAB, 0xCD
        ])
        let ciphertext = try alice.encrypt(plaintext, for: bobPeerID)

        for _ in 0...NoiseSecurityConstants.maxMessagesPerSecond {
            do {
                _ = try bob.decryptWithSessionGeneration(
                    ciphertext,
                    from: alicePeerID,
                    establishedGenerationIsReady: { _ in false }
                )
                Issue.record(
                    "Expected transport generation readiness rejection"
                )
            } catch NoiseEncryptionError.transportGenerationNotReady {
                // Expected: authorization and nonce mutation are both later.
            } catch {
                Issue.record("Unexpected readiness error: \(error)")
            }
        }

        let decrypted = try bob.decryptWithSessionGeneration(
            ciphertext,
            from: alicePeerID,
            establishedGenerationIsReady: { _ in true }
        )
        #expect(decrypted.plaintext == plaintext)
    }

    @Test("64-hex Noise key alias reuses established 16-hex session without duplicate initiation")
    func full64HexAliasReusesEstablished16HexSession() throws {
        let alice = makeNoiseService()
        let bob = makeNoiseService()
        let aliceShortID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let bobShortID = PeerID(publicKey: bob.getStaticPublicKeyData())
        let aliceFull64Hex = PeerID(hexData: alice.getStaticPublicKeyData())
        let bobFull64Hex = PeerID(hexData: bob.getStaticPublicKeyData())

        try establishSessions(alice: alice, bob: bob)

        #expect(alice.hasEstablishedSession(with: bobShortID))
        #expect(alice.hasEstablishedSession(with: bobFull64Hex))
        #expect(alice.hasSession(with: bobFull64Hex))
        #expect(bob.hasEstablishedSession(with: aliceShortID))
        #expect(bob.hasEstablishedSession(with: aliceFull64Hex))
        #expect(alice.getPeerPublicKeyData(bobFull64Hex) == bob.getStaticPublicKeyData())
        #expect(alice.getPeerFingerprint(bobFull64Hex) == alice.getPeerFingerprint(bobShortID))
        #expect(alice.sessionGeneration(for: bobFull64Hex) == alice.sessionGeneration(for: bobShortID))

        // Querying/initiating with 64-hex must reuse the existing 16-hex session.
        #expect(try alice.initiateHandshakeIfNeeded(with: bobFull64Hex) == nil)
        #expect(throws: NoiseSessionError.alreadyEstablished) {
            try alice.initiateHandshake(with: bobFull64Hex)
        }

        // Encryption/decryption across 64-hex and 16-hex aliases uses the same transport session.
        let plaintext = Data("alias-normalized".utf8)
        let ciphertext = try alice.encrypt(plaintext, for: bobFull64Hex)
        #expect(try bob.decrypt(ciphertext, from: aliceFull64Hex) == plaintext)

        // Clearing via 64-hex clears the 16-hex session and fingerprint cleanly.
        alice.clearSession(for: bobFull64Hex)
        #expect(!alice.hasSession(with: bobShortID))
        #expect(alice.getPeerFingerprint(bobShortID) == nil)

        // A forged 64-hex peer ID that does not match the remote static key still fails closed.
        let mallory = makeNoiseService()
        let forgedMsg1 = try mallory.initiateHandshake(with: bobShortID)
        let forgedMsg2 = try #require(
            try bob.processHandshakeMessage(from: aliceFull64Hex, message: forgedMsg1)
        )
        let forgedMsg3 = try #require(
            try mallory.processHandshakeMessage(from: bobShortID, message: forgedMsg2)
        )
        #expect(throws: NoiseSessionError.peerIdentityMismatch) {
            _ = try bob.processHandshakeMessage(from: aliceFull64Hex, message: forgedMsg3)
        }
    }

    @Test("Concurrent callback registration and invocation are thread-safe")
    func concurrentCallbackRegistrationAndInvocation() throws {
        let alice = makeNoiseService()
        let bob = makeNoiseService()
        let bobPeerID = PeerID(publicKey: bob.getStaticPublicKeyData())
        let unestablishedPeerID = PeerID(str: "0123456789abcdef")

        try establishSessions(alice: alice, bob: bob)

        final class InvocationCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var handshakeRequests = 0
            private var rekeyReadyCount = 0
            func recordHandshake() { lock.withLock { handshakeRequests += 1 } }
            func recordRekey() { lock.withLock { rekeyReadyCount += 1 } }
            var total: Int { lock.withLock { handshakeRequests + rekeyReadyCount } }
        }
        let counter = InvocationCounter()

        DispatchQueue.concurrentPerform(iterations: 80) { index in
            switch index % 4 {
            case 0:
                alice.onHandshakeRequired = { _ in
                    counter.recordHandshake()
                }
                alice.onRekeyHandshakeReady = { _, _ in
                    counter.recordRekey()
                }
                alice.onHandshakeRecoveryRequired = { _ in }
                alice.onSessionRestoredWithGeneration = { _, _, _ in }
            case 1:
                alice.onHandshakeRequired = nil
                alice.onRekeyHandshakeReady = nil
                alice.onHandshakeRecoveryRequired = nil
                alice.onSessionRestoredWithGeneration = nil
            case 2:
                _ = try? alice.encrypt(Data("probe".utf8), for: unestablishedPeerID)
            default:
                _ = alice.onHandshakeRequired
                _ = alice.onRekeyHandshakeReady
                _ = alice.onHandshakeRecoveryRequired
                _ = alice.onSessionRestoredWithGeneration
            }
        }

        // After concurrent churn settles, registering a callback works deterministically.
        var finalHandshakePeer: PeerID?
        var finalRekeyPeer: PeerID?
        alice.onHandshakeRequired = { finalHandshakePeer = $0 }
        alice.onRekeyHandshakeReady = { peerID, _ in finalRekeyPeer = peerID }

        #expect(throws: NoiseEncryptionError.handshakeRequired) {
            _ = try alice.encrypt(Data("final".utf8), for: unestablishedPeerID)
        }
        #expect(finalHandshakePeer == unestablishedPeerID)

        try alice._test_initiateAutomaticRekey(for: bobPeerID)
        #expect(finalRekeyPeer == bobPeerID)
        _ = counter.total
    }

    private func establishSessions(
        alice: NoiseEncryptionService,
        bob: NoiseEncryptionService
    ) throws {
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let bobPeerID = PeerID(publicKey: bob.getStaticPublicKeyData())
        let message1 = try alice.initiateHandshake(with: bobPeerID)
        let response = try bob.processHandshakeMessage(from: alicePeerID, message: message1)
        let message2 = try #require(response, "Expected handshake response")
        let final = try alice.processHandshakeMessage(from: bobPeerID, message: message2)
        let message3 = try #require(final, "Expected handshake final")
        let finalMessage = try bob.processHandshakeMessage(from: alicePeerID, message: message3)
        #expect(finalMessage == nil)
    }
}

/// Builds a service in which no time window can close while a test is still
/// stepping through the state it guards. Tests drive a handshake as
/// consecutive synchronous calls; a starved runner that stalls between two of
/// them lets any window sized to the work close first. A handshake timeout
/// then tears the half-open session down, so message 3 is answered as a fresh
/// initiation. Raising the value (20 ms to 1 s in #1483/#1491) only scaled
/// with the stall, and the production defaults were outrun too (#1737). The
/// completion grace and the rollback cooldown are windows of the same kind.
///
/// It takes no timing parameters on purpose. A test whose subject is expiry
/// fires it with `_test_fireOrdinaryInitiatorTimeout` /
/// `_test_fireOrdinaryResponderTimeout`. A test that has to watch a real
/// timer builds its own service, which `TestTimingHygieneTests` flags unless
/// it carries a waiver saying why.
private func makeNoiseService(
    keychain: KeychainManagerProtocol = MockKeychain()
) -> NoiseEncryptionService {
    // test-timing-ok: the one sanctioned construction site.
    NoiseEncryptionService(
        keychain: keychain,
        ordinaryHandshakeTimeout: TestConstants.unlosableInterval,
        ordinaryResponderHandshakeTimeout: TestConstants.unlosableInterval,
        recentInitiatorCompletionGracePeriod: TestConstants.unlosableInterval,
        ordinaryReconnectRollbackCooldown: TestConstants.unlosableInterval
    )
}

private func orderedServices() -> (
    lower: NoiseEncryptionService,
    lowerPeerID: PeerID,
    higher: NoiseEncryptionService,
    higherPeerID: PeerID
) {
    let first = makeNoiseService()
    let second = makeNoiseService()
    let firstPeerID = PeerID(publicKey: first.getStaticPublicKeyData())
    let secondPeerID = PeerID(publicKey: second.getStaticPublicKeyData())
    if firstPeerID < secondPeerID {
        return (first, firstPeerID, second, secondPeerID)
    }
    return (second, secondPeerID, first, firstPeerID)
}

private func claimPreparedRecoveryPayload(
    _ service: NoiseEncryptionService,
    request: NoiseHandshakeRecoveryRequest
) throws -> Data? {
    guard let preparation =
        try service.prepareHandshakeRecovery(request) else {
        return nil
    }
    switch preparation {
    case .ordinary(let initiation):
        return service.claimHandshakeInitiation(
            initiation,
            for: request.peerID
        )
    case .transferred:
        return nil
    }
}

private final class AuthenticationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(PeerID, String)] = []
    private var generationEntries: [(PeerID, UUID)] = []

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    var generationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return generationEntries.count
    }

    func record(peerID: PeerID, fingerprint: String) {
        lock.lock()
        entries.append((peerID, fingerprint))
        lock.unlock()
    }

    func record(peerID: PeerID, fingerprint _: String, sessionGeneration: UUID) {
        lock.lock()
        generationEntries.append((peerID, sessionGeneration))
        lock.unlock()
    }

    func generation(for peerID: PeerID) -> UUID? {
        lock.lock()
        defer { lock.unlock() }
        return generationEntries.last { $0.0 == peerID }?.1
    }
}

private final class HandshakeInitiationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storedInitiations: [NoiseHandshakeInitiation] = []
    private var storedErrorCount = 0

    var initiations: [NoiseHandshakeInitiation] {
        lock.lock()
        defer { lock.unlock() }
        return storedInitiations
    }

    var errorCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedErrorCount
    }

    func record(_ initiation: NoiseHandshakeInitiation?) {
        guard let initiation else { return }
        lock.lock()
        storedInitiations.append(initiation)
        lock.unlock()
    }

    func record(error _: Error) {
        lock.lock()
        storedErrorCount += 1
        lock.unlock()
    }
}

private final class HandshakeStartRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storedMessages: [Data] = []
    private var storedRequests: [NoiseHandshakeRecoveryRequest] = []
    private var storedErrorCount = 0
    private var storedTimeoutCount = 0
    private var storedTimeoutUptimes: [UInt64] = []

    var messages: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return storedMessages
    }

    var requests: [NoiseHandshakeRecoveryRequest] {
        lock.lock()
        defer { lock.unlock() }
        return storedRequests
    }

    var errorCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedErrorCount
    }

    var timeoutCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedTimeoutCount
    }

    var firstTimeoutUptimeNanoseconds: UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return storedTimeoutUptimes.first
    }

    func record(message: Data?) {
        guard let message else { return }
        lock.lock()
        storedMessages.append(message)
        lock.unlock()
    }

    func record(request: NoiseHandshakeRecoveryRequest) {
        lock.lock()
        storedRequests.append(request)
        lock.unlock()
    }

    func record(error _: Error) {
        lock.lock()
        storedErrorCount += 1
        lock.unlock()
    }

    func recordTimeout(
        at uptimeNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        lock.lock()
        storedTimeoutCount += 1
        storedTimeoutUptimes.append(uptimeNanoseconds)
        lock.unlock()
    }
}
