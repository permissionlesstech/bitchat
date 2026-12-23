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
        mesh.pump()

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

    // MARK: - Helpers

    private static let inventedSenderPrefix = Data(repeating: 0xA0, count: 6)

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
