//
// NoiseHandshakeBudgetTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation
import Testing
@testable import bitchat

/// A handshake packet names its sender in a field that nothing authenticates.
/// These tests hold that packets with invented or borrowed sender IDs cannot
/// spend the handshake budget that a genuine peer, or this device, depends on,
/// while the work they can force stays bounded.
@Suite("Noise handshake budgets")
struct NoiseHandshakeBudgetTests {

    @Test("Inbound handshake packets do not spend the budget for handshakes this device starts")
    func inboundPacketsDoNotSpendTheBudgetForLocalStarts() throws {
        let victim = makeNoiseService()
        let bob = makeNoiseService()
        let bobID = PeerID(publicKey: bob.getStaticPublicKeyData())

        // As many packets as the device admits in total, each from a
        // different invented sender.
        for index in 0..<NoiseSecurityConstants.maxGlobalHandshakesPerMinute {
            _ = try? victim.processHandshakeMessage(
                from: inventedPeerID(index),
                message: wellFormedMessageOne()
            )
        }
        // As many again as one peer is admitted, all claiming to be Bob.
        for _ in 0..<NoiseSecurityConstants.maxHandshakesPerMinute {
            _ = try? victim.processHandshakeMessage(
                from: bobID,
                message: wellFormedMessageOne()
            )
        }
        victim.clearSession(for: bobID)

        // The device still starts a handshake with Bob, and with a stranger.
        #expect(throws: Never.self) {
            _ = try victim.initiateHandshake(with: bobID)
        }
        let carol = makeNoiseService()
        #expect(throws: Never.self) {
            _ = try victim.initiateHandshake(
                with: PeerID(publicKey: carol.getStaticPublicKeyData())
            )
        }
    }

    @Test("Invented senders on one link use up neither a peer's own link nor a handshake this device starts")
    func inventedSendersOnOneLinkLeaveOtherBudgetsAlone() throws {
        let victim = makeNoiseService()
        let victimID = PeerID(publicKey: victim.getStaticPublicKeyData())
        let relayLink = NoiseHandshakeIngress.relayed(link: "c:relay")

        // The work stays bounded: one link gets only so many answers.
        var answered = 0
        let forgedCount = NoiseSecurityConstants.maxGlobalHandshakesPerMinute
            + NoiseSecurityConstants.maxHandshakesPerMinute
        for index in 0..<forgedCount {
            let answer = try? victim.processHandshakeMessage(
                from: inventedPeerID(index),
                message: wellFormedMessageOne(),
                ingress: relayLink
            )
            if answer != nil { answered += 1 }
        }
        #expect(answered == NoiseSecurityConstants.maxHandshakesPerMinute)

        // A peer on its own link completes its handshake.
        let bob = makeNoiseService()
        let bobID = PeerID(publicKey: bob.getStaticPublicKeyData())
        let bobLink = NoiseHandshakeIngress.linkPeer(link: "c:bob")
        let message1 = try bob.initiateHandshake(with: victimID)
        let message2 = try #require(
            try victim.processHandshakeMessage(from: bobID, message: message1, ingress: bobLink)
        )
        let message3 = try #require(
            try bob.processHandshakeMessage(from: victimID, message: message2)
        )
        #expect(
            try victim.processHandshakeMessage(from: bobID, message: message3, ingress: bobLink) == nil
        )
        #expect(victim.hasEstablishedSession(with: bobID))

        // A handshake the victim starts completes although the answer comes
        // back over the flooded link: it continues a handshake in flight.
        let carol = makeNoiseService()
        let carolID = PeerID(publicKey: carol.getStaticPublicKeyData())
        let carol1 = try victim.initiateHandshake(with: carolID)
        let carol2 = try #require(
            try carol.processHandshakeMessage(from: victimID, message: carol1)
        )
        let carol3 = try #require(
            try victim.processHandshakeMessage(from: carolID, message: carol2, ingress: relayLink)
        )
        #expect(try carol.processHandshakeMessage(from: victimID, message: carol3) == nil)
        #expect(victim.hasEstablishedSession(with: carolID))
    }

    @Test("Packets that borrow a peer's ID on another link do not use up that peer's own link")
    func aBorrowedSenderIDOnAnotherLinkLeavesThePeersOwnLinkAlone() throws {
        let victim = makeNoiseService()
        let bob = makeNoiseService()
        let victimID = PeerID(publicKey: victim.getStaticPublicKeyData())
        let bobID = PeerID(publicKey: bob.getStaticPublicKeyData())

        for _ in 0..<(2 * NoiseSecurityConstants.maxHandshakesPerMinute) {
            _ = try? victim.processHandshakeMessage(
                from: bobID,
                message: wellFormedMessageOne(),
                ingress: .relayed(link: "c:relay")
            )
        }

        let bobLink = NoiseHandshakeIngress.linkPeer(link: "c:bob")
        let message1 = try bob.initiateHandshake(with: victimID)
        let message2 = try #require(
            try victim.processHandshakeMessage(from: bobID, message: message1, ingress: bobLink)
        )
        let message3 = try #require(
            try bob.processHandshakeMessage(from: victimID, message: message2)
        )
        #expect(
            try victim.processHandshakeMessage(from: bobID, message: message3, ingress: bobLink) == nil
        )
        #expect(victim.hasEstablishedSession(with: bobID))
    }

    @Test("A handshake started in reaction to an inbound packet is charged where that packet arrived")
    func aHandshakeStartedInReactionToAPacketIsChargedWhereThePacketArrived() throws {
        let victim = makeNoiseService()
        let relayLink = NoiseHandshakeIngress.relayed(link: "c:relay")

        var started = 0
        let packetCount = NoiseSecurityConstants.maxGlobalHandshakesPerMinute
            + NoiseSecurityConstants.maxHandshakesPerMinute
        for index in 0..<packetCount {
            let initiation = try? victim.initiateHandshakeIfNeeded(
                with: inventedPeerID(index),
                inReactionTo: relayLink
            )
            if initiation != nil { started += 1 }
        }
        #expect(started == NoiseSecurityConstants.maxHandshakesPerMinute)

        // Everything the device may start on its own is still available.
        for index in 0..<NoiseSecurityConstants.maxGlobalHandshakesPerMinute {
            #expect(throws: Never.self) {
                _ = try victim.initiateHandshake(with: inventedPeerID(1_000 + index))
            }
        }
    }

    @Test("An initiation that is deferred is charged where it arrived")
    func aDeferredInitiationIsChargedWhereItArrived() throws {
        // Only the peer with the lower ID defers a crossed initiation.
        let first = makeNoiseService()
        let second = makeNoiseService()
        let firstIsLower = PeerID(publicKey: first.getStaticPublicKeyData())
            < PeerID(publicKey: second.getStaticPublicKeyData())
        let victim = firstIsLower ? first : second
        let bob = firstIsLower ? second : first
        let victimID = PeerID(publicKey: victim.getStaticPublicKeyData())
        let bobID = PeerID(publicKey: bob.getStaticPublicKeyData())
        let relayLink = NoiseHandshakeIngress.relayed(link: "c:relay")
        for index in 0..<NoiseSecurityConstants.maxHandshakesPerMinute {
            _ = try? victim.processHandshakeMessage(
                from: inventedPeerID(index),
                message: wellFormedMessageOne(),
                ingress: relayLink
            )
        }

        let message1 = try victim.initiateHandshake(with: bobID)
        let message2 = try #require(
            try bob.processHandshakeMessage(from: victimID, message: message1)
        )
        let message3 = try #require(
            try victim.processHandshakeMessage(from: bobID, message: message2, ingress: relayLink)
        )
        #expect(try bob.processHandshakeMessage(from: victimID, message: message3) == nil)

        // The link has no budget left, so the packet plans no handshake.
        #expect(throws: NoiseSecurityError.rateLimitExceeded) {
            try victim.processHandshakeMessage(
                from: bobID,
                message: wellFormedMessageOne(),
                ingress: relayLink
            )
        }
        victim._test_fireSuppressedInitiationRecovery(for: bobID)
        #expect(!victim._test_hasPendingHandshakeRecovery(for: bobID))
        #expect(victim.hasEstablishedSession(with: bobID))

        // The same packet on Bob's own link is still deferred.
        let bobLink = NoiseHandshakeIngress.linkPeer(link: "c:bob")
        #expect(
            try victim.processHandshakeMessage(
                from: bobID,
                message: wellFormedMessageOne(),
                ingress: bobLink
            ) == nil
        )
        victim._test_fireSuppressedInitiationRecovery(for: bobID)
        #expect(victim._test_hasPendingHandshakeRecovery(for: bobID))
    }

    /// `victim` has one neighbour that relays for the rest of the mesh. The
    /// forged packets arrive over that neighbour's link, as they would from a
    /// sender several hops away.
    @Test("Handshake packets with invented senders on a relay link block neither a direct peer nor a handshake this device starts")
    func inventedSendersOnARelayLinkBlockNeitherADirectPeerNorALocalStart() {
        let mesh = SimulatedMesh()
        let victim = mesh.addNode(nickname: "victim")
        let relay = mesh.addNode(nickname: "relay")
        let neighbour = mesh.addNode(nickname: "neighbour")
        let far = mesh.addNode(nickname: "far")
        mesh.connect(0, 1)
        mesh.connect(1, 3)
        mesh.announceAll()
        mesh.settleUntil {
            victim.service.canDeliverSecurely(to: relay.service.myPeerID)
        }

        let relayLink = BLEIngressLinkID.central(mesh.linkUUID(from: 1, at: 0))
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let forgedCount = NoiseSecurityConstants.maxGlobalHandshakesPerMinute
            + NoiseSecurityConstants.maxHandshakesPerMinute
        for index in 0..<forgedCount {
            victim.service._test_ingestFrame(
                BitchatPacket(
                    type: MessageType.noiseHandshake.rawValue,
                    senderID: inventedSenderID(index),
                    recipientID: Data(hexString: victim.service.myPeerID.id),
                    timestamp: nowMs + UInt64(index),
                    payload: wellFormedMessageOne(),
                    signature: nil,
                    ttl: 3
                ),
                link: relayLink
            )
        }
        settleIngestedFrames(at: victim, in: mesh)

        // The work is bounded: one link gets only so many answers a minute,
        // and a refused packet starts nothing.
        let toInventedSenders = mesh.emittedPackets(from: 0).filter {
            $0.type == MessageType.noiseHandshake.rawValue
                && $0.recipientID?.prefix(6) == Self.inventedSenderPrefix
        }
        #expect(
            toInventedSenders.count == NoiseSecurityConstants.maxHandshakesPerMinute
        )
        #expect(
            toInventedSenders.allSatisfy {
                $0.payload.count != NoiseSecurityConstants.xxInitialMessageSize
            }
        )

        // A peer that arrives on its own link completes its handshake.
        mesh.connect(0, 2)
        mesh.announceAll()
        mesh.settleUntil {
            victim.service.canDeliverSecurely(to: neighbour.service.myPeerID)
                && neighbour.service.canDeliverSecurely(to: victim.service.myPeerID)
        }
        #expect(victim.service.canDeliverSecurely(to: neighbour.service.myPeerID))
        #expect(neighbour.service.canDeliverSecurely(to: victim.service.myPeerID))

        // A handshake the victim starts completes too, although the answer
        // comes back over the link the forged packets used.
        victim.service.triggerHandshake(with: far.service.myPeerID)
        mesh.settleUntil {
            victim.service.canDeliverSecurely(to: far.service.myPeerID)
                && far.service.canDeliverSecurely(to: victim.service.myPeerID)
        }
        #expect(victim.service.canDeliverSecurely(to: far.service.myPeerID))
        #expect(far.service.canDeliverSecurely(to: victim.service.myPeerID))
    }

    // MARK: - A handshake in flight and a link with no budget left

    @Test("A packet that does not authenticate has no effect on a handshake this device started when its link has no budget left")
    func aPacketThatDoesNotAuthenticateLeavesAHandshakeThisDeviceStartedAlone() throws {
        let victim = makeNoiseService()
        let bob = makeNoiseService()
        let mallory = makeNoiseService()
        let victimID = PeerID(publicKey: victim.getStaticPublicKeyData())
        let bobID = PeerID(publicKey: bob.getStaticPublicKeyData())
        let relayLink = NoiseHandshakeIngress.relayed(link: "c:relay")
        useUpBudget(of: relayLink, at: victim)

        // The victim starts a handshake with Bob as the mesh does, with a
        // retry if the attempt fails, and Bob answers it.
        let initiation = try #require(
            try victim.initiateHandshakeIfNeeded(with: bobID, retryOnTimeout: true)
        )
        let message1 = try #require(victim.claimHandshakeInitiation(initiation, for: bobID))
        let message2 = try #require(
            try bob.processHandshakeMessage(from: victimID, message: message1)
        )

        // Three packets that claim to be that answer: one byte, a valid
        // ephemeral key followed by bytes that do not decrypt, and a
        // well-formed message 2 that proves somebody else's static key.
        let impostorAnswer = try #require(
            try mallory.processHandshakeMessage(from: victimID, message: message1)
        )
        let forgedAnswers = [
            Data([0x00]),
            wellFormedMessageOne() + Data(repeating: 0xAB, count: 64),
            impostorAnswer
        ]
        for forged in forgedAnswers {
            let reply = try? victim.processHandshakeMessage(
                from: bobID,
                message: forged,
                ingress: relayLink
            )
            #expect(reply == nil)
            #expect(victim.hasSession(with: bobID))
            #expect(!victim.hasEstablishedSession(with: bobID))
            #expect(!victim._test_hasPendingHandshakeRecovery(for: bobID))
        }

        // Bob's answer still completes the handshake it was written for.
        let message3 = try #require(
            try victim.processHandshakeMessage(from: bobID, message: message2, ingress: relayLink)
        )
        #expect(try bob.processHandshakeMessage(from: victimID, message: message3) == nil)
        #expect(victim.hasEstablishedSession(with: bobID))
        #expect(bob.hasEstablishedSession(with: victimID))
    }

    @Test("A packet that does not authenticate has no effect on a handshake this device answers when its link has no budget left")
    func aPacketThatDoesNotAuthenticateLeavesAHandshakeThisDeviceAnswersAlone() throws {
        // Only the peer with the higher ID gives up its own initiation for a
        // crossed one. The responder that takes its place owns the retry.
        let first = makeNoiseService()
        let second = makeNoiseService()
        let firstIsLower = PeerID(publicKey: first.getStaticPublicKeyData())
            < PeerID(publicKey: second.getStaticPublicKeyData())
        let victim = firstIsLower ? second : first
        let bob = firstIsLower ? first : second
        let victimID = PeerID(publicKey: victim.getStaticPublicKeyData())
        let bobID = PeerID(publicKey: bob.getStaticPublicKeyData())
        let relayLink = NoiseHandshakeIngress.relayed(link: "c:relay")
        let bobLink = NoiseHandshakeIngress.linkPeer(link: "c:bob")
        useUpBudget(of: relayLink, at: victim)

        _ = try #require(
            try victim.initiateHandshakeIfNeeded(with: bobID, retryOnTimeout: true)
        )
        let message1 = try bob.initiateHandshake(with: victimID)
        let message2 = try #require(
            try victim.processHandshakeMessage(from: bobID, message: message1, ingress: bobLink)
        )
        #expect(victim.isAwaitingResponderHandshakeCompletion(with: bobID))
        let message3 = try #require(
            try bob.processHandshakeMessage(from: victimID, message: message2)
        )

        // Two packets that claim to be Bob's message 3.
        let forgedCompletions = [
            Data([0x00]),
            Data(repeating: 0xAB, count: 64)
        ]
        for forged in forgedCompletions {
            let reply = try? victim.processHandshakeMessage(
                from: bobID,
                message: forged,
                ingress: relayLink
            )
            #expect(reply == nil)
            #expect(victim.isAwaitingResponderHandshakeCompletion(with: bobID))
            #expect(!victim._test_hasPendingHandshakeRecovery(for: bobID))
        }

        // Bob's message 3 still completes the handshake it was written for.
        #expect(
            try victim.processHandshakeMessage(from: bobID, message: message3, ingress: bobLink) == nil
        )
        #expect(victim.hasEstablishedSession(with: bobID))
        #expect(bob.hasEstablishedSession(with: victimID))
    }

    @Test("A packet that ends a handshake in flight is charged where it arrived")
    func aPacketThatEndsAHandshakeInFlightIsChargedWhereItArrived() throws {
        let victim = makeNoiseService()
        let victimID = PeerID(publicKey: victim.getStaticPublicKeyData())
        let relayLink = NoiseHandshakeIngress.relayed(link: "c:relay")

        // Twice as many handshakes in flight as the link may end. Each gets
        // a well-formed answer that proves a static key other than the one
        // the claimed sender must have.
        var ended = 0
        for index in 0..<(2 * NoiseSecurityConstants.maxHandshakesPerMinute) {
            let peerID = inventedPeerID(index)
            let message1 = try victim.initiateHandshake(with: peerID)
            let impostorAnswer = try #require(
                try makeNoiseService().processHandshakeMessage(from: victimID, message: message1)
            )
            _ = try? victim.processHandshakeMessage(
                from: peerID,
                message: impostorAnswer,
                ingress: relayLink
            )
            #expect(!victim.hasEstablishedSession(with: peerID))
            if !victim.hasSession(with: peerID) { ended += 1 }
        }
        #expect(ended == NoiseSecurityConstants.maxHandshakesPerMinute)

        // Those endings were all the link had: it starts nothing either.
        #expect(throws: NoiseSecurityError.rateLimitExceeded) {
            try victim.processHandshakeMessage(
                from: inventedPeerID(1_000),
                message: wellFormedMessageOne(),
                ingress: relayLink
            )
        }
    }

    /// With real engines. `victim` reaches `far` only through `relay`, so
    /// the forged packets and the genuine answer arrive over the same link.
    @Test("Forged packets on a relay link with no budget left neither end a handshake this device started nor make it send anything")
    func forgedPacketsOnAUsedUpRelayLinkEndNothingAndSendNothing() throws {
        let mesh = SimulatedMesh()
        let victim = mesh.addNode(nickname: "victim")
        let relay = mesh.addNode(nickname: "relay")
        let far = mesh.addNode(nickname: "far")
        mesh.connect(0, 1)
        mesh.connect(1, 2)
        mesh.announceAll()
        mesh.settleUntil {
            victim.service.canDeliverSecurely(to: relay.service.myPeerID)
        }
        let farID = far.service.myPeerID
        let victimIDData = try #require(Data(hexString: victim.service.myPeerID.id))
        let farIDData = try #require(Data(hexString: farID.id))
        let victimNoise = victim.service.noiseService

        let relayLink = BLEIngressLinkID.central(mesh.linkUUID(from: 1, at: 0))
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        func handshakePacket(from senderID: Data, _ payload: Data, offset: Int) -> BitchatPacket {
            BitchatPacket(
                type: MessageType.noiseHandshake.rawValue,
                senderID: senderID,
                recipientID: victimIDData,
                timestamp: nowMs + UInt64(offset),
                payload: payload,
                signature: nil,
                ttl: 3
            )
        }

        // Invented senders use up what the relay link may start in a minute.
        for index in 0..<NoiseSecurityConstants.maxHandshakesPerMinute {
            victim.service._test_ingestFrame(
                handshakePacket(from: inventedSenderID(index), wellFormedMessageOne(), offset: index),
                link: relayLink
            )
        }
        settleIngestedFrames(at: victim, in: mesh)

        // The victim starts a handshake with the far peer while the far peer
        // is out of range, so the handshake stays in flight. The victim also
        // relays what the relay sends to the far peer, so only its own
        // packets count. The harness has no physical links and the engine
        // offers a directed packet again until one takes it, so the same
        // message 1 can be captured twice.
        func initiationsToFar() -> [BitchatPacket] {
            mesh.emittedPackets(from: 0).filter {
                $0.type == MessageType.noiseHandshake.rawValue
                    && $0.senderID == victimIDData
                    && $0.recipientID == farIDData
                    && $0.payload.count == NoiseSecurityConstants.xxInitialMessageSize
            }
        }
        func distinctInitiationsToFar() -> Set<Data> {
            Set(initiationsToFar().map(\.payload))
        }
        mesh.silence(1, 2)
        victim.service.triggerHandshake(with: farID)
        mesh.settleUntil { !initiationsToFar().isEmpty }
        let initiation = try #require(initiationsToFar().first)
        #expect(victimNoise.hasSession(with: farID))

        // Packets that claim to be the far peer's answer arrive on the relay link.
        let forgedAnswers = [
            Data([0x00]),
            wellFormedMessageOne() + Data(repeating: 0xAB, count: 64)
        ]
        for (index, forged) in forgedAnswers.enumerated() {
            victim.service._test_ingestFrame(
                handshakePacket(from: farIDData, forged, offset: 1_000 + index),
                link: relayLink
            )
        }
        settleIngestedFrames(at: victim, in: mesh)
        #expect(victimNoise.hasSession(with: farID))
        #expect(!victimNoise.hasEstablishedSession(with: farID))
        // A retry is on record from the moment it is asked for, before
        // anything is sent, so none on record means none will follow.
        #expect(!victimNoise._test_hasPendingHandshakeRecovery(for: farID))
        #expect(distinctInitiationsToFar() == [initiation.payload])

        // The far peer comes back into range and gets the initiation it
        // missed. Its answer completes that same handshake.
        mesh.connect(1, 2)
        far.service._test_ingestFrame(
            initiation,
            link: .central(mesh.linkUUID(from: 1, at: 2))
        )
        mesh.settleUntil {
            victim.service.canDeliverSecurely(to: farID)
                && far.service.canDeliverSecurely(to: victim.service.myPeerID)
        }
        #expect(victim.service.canDeliverSecurely(to: farID))
        #expect(far.service.canDeliverSecurely(to: victim.service.myPeerID))
        #expect(distinctInitiationsToFar() == [initiation.payload])
    }

    // MARK: - Helpers

    private static let inventedSenderPrefix = Data(repeating: 0xA0, count: 6)

    /// Waits until `node` has processed the handshake frames that a test gave
    /// it directly. Such a frame takes two turns of the engine: one that
    /// attributes it to its link and one that processes it. `pump` alone waits
    /// for only one turn when no packet is on its way.
    private func settleIngestedFrames(at node: SimulatedMesh.Node, in mesh: SimulatedMesh) {
        node.service._test_fenceEngine()
        node.service._test_fenceEngine()
        mesh.pump()
    }

    /// Spends everything `ingress` may start in a minute at `service`, with
    /// initiations from invented senders.
    private func useUpBudget(
        of ingress: NoiseHandshakeIngress,
        at service: NoiseEncryptionService
    ) {
        for index in 0..<NoiseSecurityConstants.maxHandshakesPerMinute {
            _ = try? service.processHandshakeMessage(
                from: inventedPeerID(index),
                message: wellFormedMessageOne(),
                ingress: ingress
            )
        }
        #expect(throws: NoiseSecurityError.rateLimitExceeded) {
            try service.processHandshakeMessage(
                from: inventedPeerID(NoiseSecurityConstants.maxHandshakesPerMinute),
                message: wellFormedMessageOne(),
                ingress: ingress
            )
        }
    }

    private func inventedSenderID(_ index: Int) -> Data {
        Self.inventedSenderPrefix + Data([UInt8(index >> 8), UInt8(index & 0xFF)])
    }

    private func inventedPeerID(_ index: Int) -> PeerID {
        PeerID(hexData: inventedSenderID(index))
    }

    /// The 32 bytes of a Noise XX message 1: a valid ephemeral public key.
    private func wellFormedMessageOne() -> Data {
        Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
    }
}

/// No time window may close while a test steps through the state it guards,
/// so every one is longer than a test run. See `TestConstants.unlosableInterval`.
private func makeNoiseService() -> NoiseEncryptionService {
    NoiseEncryptionService(
        keychain: MockKeychain(),
        ordinaryHandshakeTimeout: TestConstants.unlosableInterval,
        ordinaryResponderHandshakeTimeout: TestConstants.unlosableInterval,
        recentInitiatorCompletionGracePeriod: TestConstants.unlosableInterval,
        ordinaryReconnectRollbackCooldown: TestConstants.unlosableInterval
    )
}
