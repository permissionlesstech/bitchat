import BitFoundation
import Foundation
import Testing
@testable import bitchat

/// Real Noise XX and simulated physical admission. Observing a generic packet
/// tap does not count as a successful CoreBluetooth write.
struct BLERotatingPresenceSenderTests {
    private final class Radio {
        var acceptBinding = true
        var acceptHint = true
        var attempts: [(link: BLEIngressLinkID, packet: BitchatPacket)] = []
        var routed: [BitchatPacket] = []

        func admit(_ link: BLEIngressLinkID, _ packet: BitchatPacket) -> Bool {
            attempts.append((link, packet))
            return packet.type == MessageType.noiseEncrypted.rawValue ? acceptBinding : acceptHint
        }
    }

    private struct Fixture {
        let sender = makeService()
        let receiver = makeService()
        let radio = Radio()
        let date: Date
        let generation: UUID
        var peer: PeerID { receiver.myPeerID }

        static func makeService() -> BLEService {
            let keychain = MockKeychain()
            return BLEService(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                identityManager: MockIdentityManager(keychain),
                initializeBluetoothManagers: false,
                noiseHandshakeTimeout: TestConstants.unlosableInterval,
                noiseResponderHandshakeTimeout: TestConstants.unlosableInterval,
                engineScheduler: BLEEngineManualScheduler()
            )
        }

        init(date: Date = Date(timeIntervalSince1970: 360_000)) throws {
            self.date = date
            sender._test_rotatingPresenceEnabled = false
            receiver._test_rotatingPresenceEnabled = false
            let first = try sender._test_noiseInitiateHandshake(with: receiver.myPeerID)
            let second = try #require(try receiver._test_noiseProcessHandshakeMessage(
                from: sender.myPeerID, message: first
            ))
            let third = try #require(try sender._test_noiseProcessHandshakeMessage(
                from: receiver.myPeerID, message: second
            ))
            _ = try receiver._test_noiseProcessHandshakeMessage(from: sender.myPeerID, message: third)
            sender._test_fenceEngine()
            receiver._test_fenceEngine()
            generation = try #require(sender.noiseService.sessionGeneration(for: receiver.myPeerID))
            sender._test_bindCentral("direct", to: peer)
            sender._test_markNoiseAuthenticatedCentral("direct", to: peer)
            sender.onEngine {
                sender._test_rotatingPresenceEnabled = true
                sender._test_presenceAdmission = radio.admit
                sender._test_onOutboundPacket = { [radio] packet in
                    if packet.type == MessageType.noiseEncrypted.rawValue ||
                       packet.type == MessageType.announceV2.rawValue {
                        radio.routed.append(packet)
                    }
                }
            }
        }

        func receiveBinding(
            link: BLEIngressLinkID? = .central("direct"), peerClockOffset: TimeInterval = 0
        ) throws {
            let remoteDate = date.addingTimeInterval(peerClockOffset)
            let binding = try #require(receiver.noiseService.localRotationBinding(at: remoteDate))
            let content = AuthenticatedPeerStatePacket(
                capabilities: .privateMedia,
                signingPublicKey: receiver.noiseService.getSigningPublicKeyData(),
                rotationBinding: binding
            )
            let proof = try #require(content.encode())
            sender.onEngine {
                sender.handleAuthenticatedPeerState(
                    proof, from: peer, sessionGeneration: generation, directLink: link, at: date
                )
            }
        }

        func refresh(after seconds: TimeInterval = 0) {
            sender.onEngine { sender.refreshRotatingPresence(at: date.addingTimeInterval(seconds)) }
        }

        func decryptedState(_ packet: BitchatPacket) throws -> AuthenticatedPeerStatePacket {
            let plaintext = try receiver.noiseService.decrypt(packet.payload, from: sender.myPeerID)
            try #require(plaintext.first == NoisePayloadType.authenticatedPeerState.rawValue)
            return try #require(AuthenticatedPeerStatePacket.decode(from: Data(plaintext.dropFirst())))
        }
    }

    enum FinalFlight: CaseIterable, Sendable {
        case accepted, busy, relayed, routed, syncResponse, unbound, staleIngress, disabled
    }

    @Test(arguments: FinalFlight.allCases)
    func finalHandshakeUsesOnlyMessageTwoIngress(_ scenario: FinalFlight) throws {
        let initiator = Fixture.makeService()
        let responder = Fixture.makeService()
        let peer = responder.myPeerID
        let radio = Radio()
        initiator._test_rotatingPresenceEnabled = scenario != .disabled
        responder._test_rotatingPresenceEnabled = true
        initiator._test_bindCentral("old", to: peer)
        initiator._test_markNoiseAuthenticatedCentral("old", to: peer)
        if scenario != .unbound { initiator._test_bindCentral("current", to: peer) }
        initiator._test_presenceAdmission = { link, packet in
            radio.attempts.append((link, packet))
            return scenario != .busy
        }
        initiator._test_onOutboundPacket = { packet in
            if packet.type == MessageType.noiseHandshake.rawValue { radio.routed.append(packet) }
        }
        let first = try initiator._test_noiseInitiateHandshake(with: peer)
        let second = try #require(try responder._test_noiseProcessHandshakeMessage(
            from: initiator.myPeerID, message: first
        ))
        let incoming = BitchatPacket(
            type: MessageType.noiseHandshake.rawValue, senderID: responder.myPeerIDData,
            recipientID: initiator.myPeerIDData, timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: second, signature: nil,
            ttl: scenario == .relayed ? initiator.messageTTL - 1 : initiator.messageTTL,
            route: scenario == .routed ? [Data(repeating: 1, count: 8)] : nil,
            isRSR: scenario == .syncResponse
        )
        // Exercise a real candidate completion while independently controlling
        // physical ingress and the packet registry's recorded first arrival.
        initiator.onEngine {
            _ = initiator._test_recordIngressIfNew(
                packet: incoming, linkID: scenario == .staleIngress ? "old" : "current"
            )
            initiator.activePacketIngressLink = .central("current")
            defer { initiator.activePacketIngressLink = nil }
            initiator.handleNoiseHandshake(incoming, from: peer)
        }
        initiator._test_fenceEngine()
        #expect(initiator.canDeliverSecurely(to: peer))
        let authorized = initiator._test_isNoiseAuthenticatedCentral("current", for: peer)
        #expect(authorized == (scenario == .accepted || scenario == .disabled))
        let old = initiator._test_isNoiseAuthenticatedCentral("old", for: peer)
        #expect(old == (scenario == .disabled))
        #expect(radio.attempts.allSatisfy { $0.link == .central("current") })
        if scenario != .accepted {
            #expect(radio.routed.count == 1)
            #expect(radio.attempts.count == (scenario == .busy ? 1 : 0))
            return
        }
        #expect(radio.routed.isEmpty)
        try #require(radio.attempts.count == 2)
        let final = radio.attempts[0].packet
        #expect(final.type == MessageType.noiseHandshake.rawValue)
        #expect(final.ttl == initiator.messageTTL)
        #expect(radio.attempts[1].packet.type == MessageType.noiseEncrypted.rawValue)
        let owner = initiator.myPeerID
        let link = BLEIngressLinkID.peripheral("return")
        let date = Date()
        let binding = try #require(responder.noiseService.localRotationBinding(at: date))
        let presence = try #require(initiator.noiseService.rotatingPresence(
            binding: binding, remoteStatic: responder.noiseService.getStaticPublicKeyData(),
            signingKey: responder.noiseService.getSigningPublicKeyData(), at: date
        ))
        let responses = Radio()
        var outcomes: [String] = []
        responder.onEngine {
            responder.linkBindings.bindPeripheral("return", to: owner)
            responder.linkBindings.bindCentral("opposite", to: owner)
            responder._test_presenceAdmission = responses.admit
            responder._test_presenceOutcome = { _, outcome in outcomes.append(outcome) }
            // M3, peer state and the hint can arrive before the queue has
            // installed the responder's newly authenticated generation.
            for frame in [final, radio.attempts[1].packet, presence.outgoing] {
                responder.attributeAndHandlePacket(frame, link: link, linkDescription: "test")
            }
        }
        for _ in 0..<3 { responder._test_fenceEngine() }
        #expect(responder.canDeliverSecurely(to: owner))
        #expect(responder.onEngine { responder.currentNoiseAuthenticatedLinks(to: owner) } == [link])
        #expect(outcomes.contains("hint-accepted"))
        #expect(responses.attempts.allSatisfy { $0.link == link })
    }

    @Test func backToBackFramesUseTheNoiseQueueAcrossRollover() throws {
        let f = try Fixture(date: Date())
        let receiver = f.receiver
        let owner = f.sender.myPeerID
        let link = BLEIngressLinkID.central("return")
        receiver._test_bindCentral("return", to: owner)
        receiver._test_markNoiseAuthenticatedCentral("return", to: owner)
        receiver._test_bindCentral("other", to: owner)
        var outcomes: [String] = []
        receiver.onEngine {
            receiver._test_rotatingPresenceEnabled = true
            receiver._test_presenceAdmission = { _, _ in true }
            receiver._test_presenceOutcome = { _, result in outcomes.append(result) }
        }
        try f.receiveBinding()
        for hour in 0...1 {
            if hour == 1 { f.refresh(after: 3600) }
            try #require(f.radio.attempts.count == (hour + 1) * 2)
            let proof = f.radio.attempts[hour * 2].packet
            let hint = f.radio.attempts[hour * 2 + 1].packet
            // A single serial turn reproduces the BLE burst deterministically.
            receiver.onEngine {
                receiver.attributeAndHandlePacket(proof, link: link, linkDescription: "test")
                receiver.attributeAndHandlePacket(hint, link: .central("other"), linkDescription: "test")
                receiver.attributeAndHandlePacket(hint, link: link, linkDescription: "test")
                receiver.attributeAndHandlePacket(hint, link: link, linkDescription: "test")
            }
            receiver._test_fenceEngine()
            #expect(outcomes.filter { $0 == "hint-accepted" }.count == hour + 1)
            #expect(outcomes.filter { $0 == "hint-duplicate" }.count == hour + 1)
            #expect(outcomes.filter { $0 == "hint-unauthenticated-link" }.count == hour + 1)
            #expect(!outcomes.contains("hint-no-binding"))
            receiver.onEngine {
                #expect(receiver.ingressLinks.record(for: hint) == nil)
            }
        }
    }

    @Test func directProofPrecedesHintOnSameLinkAndFitsCommonWriteLimit() throws {
        let f = try Fixture()
        f.sender._test_bindCentral("second", to: f.peer)
        f.sender._test_markNoiseAuthenticatedCentral("second", to: f.peer)
        try f.receiveBinding()
        try f.receiveBinding()
        f.refresh()
        let attempts = f.radio.attempts
        try #require(attempts.count == 2)
        #expect(attempts.allSatisfy { $0.link == .central("direct") })
        #expect(f.radio.routed.isEmpty)
        let proof = attempts[0].packet
        #expect(proof.type == MessageType.noiseEncrypted.rawValue)
        #expect(proof.signature == nil && proof.route == nil && proof.ttl == 1)
        let wire = try #require(proof.toBinaryData(padding: false))
        #expect(wire.count <= 182)
        let state = try f.decryptedState(proof)
        let binding = try #require(state.rotationBinding)
        let expected = try #require(f.receiver.noiseService.rotatingPresence(
            binding: binding, remoteStatic: f.sender.noiseService.getStaticPublicKeyData(),
            signingKey: state.signingPublicKey, at: f.date
        ))
        #expect(expected.matches(attempts[1].packet, at: f.date))
        f.refresh(after: 3600)
        f.refresh(after: 3600)
        #expect(f.radio.attempts.map { $0.packet.type } == [
            MessageType.noiseEncrypted.rawValue, MessageType.announceV2.rawValue,
            MessageType.noiseEncrypted.rawValue, MessageType.announceV2.rawValue
        ])
    }

    @Test func fastPeerRolloverLogsTheNewBindingWithoutRepeatingOurHint() throws {
        let f = try Fixture()
        var accepted: [UInt32] = []
        f.sender.onEngine {
            f.sender._test_presenceOutcome = { epoch, outcome in
                if outcome == "binding-accepted", let epoch { accepted.append(epoch) }
            }
        }

        try f.receiveBinding()
        try f.receiveBinding(peerClockOffset: 3600)
        try f.receiveBinding(peerClockOffset: 3600)
        #expect(accepted == [100, 101])
        let hintType = MessageType.announceV2.rawValue
        #expect(f.radio.attempts.filter { $0.packet.type == hintType }.count == 1)

        f.refresh(after: 3600)
        f.refresh(after: 3600)
        let hints = f.radio.attempts.filter { $0.packet.type == hintType }
        #expect(hints.map { $0.packet.timestamp / 3_600_000 } == [100, 101])
    }

    @Test func rejectedFramesRetryWithoutLeakingBindingsToRoutedFallback() throws {
        let f = try Fixture()
        f.radio.acceptBinding = false
        try f.receiveBinding()
        #expect(f.radio.attempts.map { $0.packet.type } == [MessageType.noiseEncrypted.rawValue])
        try #require(f.radio.routed.count == 1)
        let fallback = try f.decryptedState(f.radio.routed[0])
        #expect(fallback.rotationBinding == nil)
        f.radio.acceptBinding = true
        f.radio.acceptHint = false
        f.refresh()
        #expect(f.radio.attempts.map { $0.packet.type } == [
            MessageType.noiseEncrypted.rawValue, MessageType.noiseEncrypted.rawValue,
            MessageType.announceV2.rawValue
        ])
        f.radio.acceptHint = true
        f.refresh()
        f.refresh()
        #expect(f.radio.attempts.count == 4)
        #expect(f.radio.attempts.last?.packet.type == MessageType.announceV2.rawValue)
        #expect(f.radio.routed.count == 1)
    }

    @Test func longSleepAllowsOneNewProofButNoHintUntilRemoteRenews() throws {
        let f = try Fixture()
        try f.receiveBinding()
        f.refresh(after: 7_200)
        f.refresh(after: 7_200)
        #expect(f.radio.attempts.map { $0.packet.type } == [
            MessageType.noiseEncrypted.rawValue, MessageType.announceV2.rawValue,
            MessageType.noiseEncrypted.rawValue
        ])
    }

    @Test func unprovenIngressCannotEnableHints() throws {
        let f = try Fixture()
        f.sender._test_bindCentral("unverified", to: f.peer)
        try f.receiveBinding(link: .central("unverified"))
        f.refresh()
        #expect(f.radio.attempts.allSatisfy { $0.packet.type != MessageType.announceV2.rawValue })
        #expect(f.sender.privateMediaSessions.hasAuthenticatedState(for: f.peer, generation: f.generation))
    }

    @Test func retryRequiresLiveLinkAndGeneration() throws {
        let f = try Fixture()
        f.radio.acceptHint = false
        try f.receiveBinding()
        try #require(f.radio.attempts.count == 2)
        f.radio.acceptHint = true
        f.sender.onEngine { f.sender.linkAuth.retireLink(.central("direct")) }
        f.refresh()
        #expect(f.radio.attempts.count == 2)
        f.sender._test_bindCentral("replacement", to: f.peer)
        f.sender._test_markNoiseAuthenticatedCentral("replacement", to: f.peer)
        f.refresh()
        #expect(f.radio.attempts.suffix(2).map { $0.link } == [.central("replacement"), .central("replacement")])
        #expect(f.radio.attempts.suffix(2).map { $0.packet.type } == [
            MessageType.noiseEncrypted.rawValue, MessageType.announceV2.rawValue
        ])
        f.sender.noiseService.clearSession(for: f.peer)
        f.refresh(after: 3600)
        #expect(f.radio.attempts.count == 4)
    }
}
