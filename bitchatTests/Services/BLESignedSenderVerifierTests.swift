import BitFoundation
import Foundation
import Testing
@testable import bitchat

/// Real keys, real signatures and the real stores, so a fault between the
/// live registry and the saved identities shows up here.
struct BLESignedSenderVerifierTests {
    private final class Rig {
        let peers = BLEPeerRegistryStore()
        let identities = SecureIdentityStateManager(MockKeychain())
        let localIdentity: BLELocalIdentityStateStore
        var noiseService: NoiseEncryptionService
        private(set) lazy var verifier = BLESignedSenderVerifier(
            peers: peers,
            identities: identities,
            localIdentity: localIdentity,
            currentNoiseService: { [weak self] in self?.noiseService }
        )

        init() {
            let noiseService = NoiseEncryptionService(keychain: MockKeychain())
            self.noiseService = noiseService
            localIdentity = BLELocalIdentityStateStore(
                peerID: PeerID(publicKey: noiseService.getStaticPublicKeyData()),
                nickname: "Me"
            )
        }

        func announce(_ peer: Peer, nickname: String) {
            _ = peers.mutate {
                $0.upsertVerifiedAnnounce(
                    peerID: peer.id,
                    nickname: nickname,
                    noisePublicKey: peer.noiseKey,
                    signingPublicKey: peer.service.getSigningPublicKeyData(),
                    isConnected: true,
                    now: Date(),
                    capabilities: nil,
                    bridgeGeohash: nil
                )
            }
        }

        func saveIdentity(of peer: Peer, nickname: String) {
            identities.upsertCryptographicIdentity(
                fingerprint: peer.noiseKey.sha256Fingerprint(),
                noisePublicKey: peer.noiseKey,
                signingPublicKey: peer.service.getSigningPublicKeyData(),
                claimedNickname: nickname
            )
        }
    }

    private struct Peer {
        let service = NoiseEncryptionService(keychain: MockKeychain())
        var noiseKey: Data { service.getStaticPublicKeyData() }
        var id: PeerID { PeerID(publicKey: noiseKey) }
    }

    private static let bothLevels: [BLESignedSenderVerifier.Level] = [.liveKey, .liveKeyOrSavedIdentity]

    private func makePacket(from sender: PeerID) -> BitchatPacket {
        BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(hexString: sender.id) ?? Data(),
            recipientID: nil,
            timestamp: 1_000_000,
            payload: Data("hello mesh".utf8),
            signature: nil,
            ttl: TransportConfig.messageTTLDefault
        )
    }

    private func signed(_ sender: PeerID, by signer: NoiseEncryptionService) throws -> BitchatPacket {
        try #require(signer.signPacket(makePacket(from: sender)))
    }

    @Test(arguments: bothLevels)
    func liveKeyAcceptsBeforeTheIdentityIsSaved(level: BLESignedSenderVerifier.Level) throws {
        let rig = Rig()
        let alice = Peer()
        rig.announce(alice, nickname: "Alice")

        let sender = rig.verifier.verify(try signed(alice.id, by: alice.service), claimedSender: alice.id, level: level)

        #expect(sender?.peerID == alice.id)
        #expect(sender?.displayName == "Alice")
    }

    @Test(arguments: bothLevels)
    func unknownPeerIsRefused(level: BLESignedSenderVerifier.Level) throws {
        let rig = Rig()
        let stranger = Peer()

        #expect(rig.verifier.verify(try signed(stranger.id, by: stranger.service), claimedSender: stranger.id, level: level) == nil)
    }

    @Test(arguments: bothLevels)
    func unsignedPacketFromAKnownPeerIsRefused(level: BLESignedSenderVerifier.Level) {
        let rig = Rig()
        let alice = Peer()
        rig.announce(alice, nickname: "Alice")
        rig.saveIdentity(of: alice, nickname: "Alice")

        #expect(rig.verifier.verify(makePacket(from: alice.id), claimedSender: alice.id, level: level) == nil)
    }

    @Test(arguments: bothLevels)
    func spoofedSenderIsRefused(level: BLESignedSenderVerifier.Level) throws {
        let rig = Rig()
        let alice = Peer()
        let mallory = Peer()
        rig.announce(alice, nickname: "Alice")
        rig.saveIdentity(of: alice, nickname: "Alice")

        #expect(rig.verifier.verify(try signed(alice.id, by: mallory.service), claimedSender: alice.id, level: level) == nil)
    }

    @Test(arguments: bothLevels)
    func connectedPeerWithoutASigningKeyIsRefused(level: BLESignedSenderVerifier.Level) throws {
        let rig = Rig()
        let bob = Peer()
        rig.peers.mutate {
            $0.upsert(BLEPeerInfo(
                peerID: bob.id,
                nickname: "Bob",
                isConnected: true,
                noisePublicKey: bob.noiseKey,
                signingPublicKey: nil,
                isVerifiedNickname: false,
                lastSeen: Date()
            ))
        }

        #expect(rig.verifier.verify(try signed(bob.id, by: bob.service), claimedSender: bob.id, level: level) == nil)
    }

    @Test
    func savedIdentityCountsOnlyAtTheWiderLevel() throws {
        let rig = Rig()
        let carol = Peer()
        rig.saveIdentity(of: carol, nickname: "Carol")
        let packet = try signed(carol.id, by: carol.service)

        let sender = rig.verifier.verify(packet, claimedSender: carol.id, level: .liveKeyOrSavedIdentity)
        #expect(sender?.peerID == carol.id)
        #expect(sender?.displayName == "Carol")
        #expect(rig.verifier.verify(packet, claimedSender: carol.id, level: .liveKey) == nil)
    }

    @Test
    func localPetnameWinsOverTheClaimedNickname() throws {
        let rig = Rig()
        let carol = Peer()
        rig.saveIdentity(of: carol, nickname: "Carol")
        rig.identities.updateSocialIdentity(SocialIdentity(
            fingerprint: carol.noiseKey.sha256Fingerprint(),
            localPetname: "Sister",
            claimedNickname: "Carol",
            trustLevel: .casual,
            isFavorite: false,
            isBlocked: false,
            notes: nil
        ))
        let packet = try signed(carol.id, by: carol.service)

        #expect(rig.verifier.verify(packet, claimedSender: carol.id, level: .liveKeyOrSavedIdentity)?.displayName == "Sister")
        #expect(rig.verifier.savedIdentityName(for: packet, claimedSender: carol.id) == "Sister")
    }

    @Test
    func savedIdentityNameNeedsAMatchingSignature() throws {
        let rig = Rig()
        let carol = Peer()
        let mallory = Peer()
        rig.saveIdentity(of: carol, nickname: "Carol")

        #expect(rig.verifier.savedIdentityName(for: try signed(carol.id, by: mallory.service), claimedSender: carol.id) == nil)
        #expect(rig.verifier.savedIdentityName(for: makePacket(from: carol.id), claimedSender: carol.id) == nil)
    }

    @Test(arguments: bothLevels)
    func ownPacketIsCheckedAgainstOurOwnKey(level: BLESignedSenderVerifier.Level) throws {
        let rig = Rig()
        let mallory = Peer()
        let ownID = rig.localIdentity.snapshot().peerID

        let sender = rig.verifier.verify(try signed(ownID, by: rig.noiseService), claimedSender: ownID, level: level)
        #expect(sender?.peerID == ownID)
        #expect(sender?.displayName == "Me")
        #expect(rig.verifier.verify(try signed(ownID, by: mallory.service), claimedSender: ownID, level: level) == nil)
    }

    @Test
    func identityChangeReplacesOurOwnKey() throws {
        let rig = Rig()
        let ownID = rig.localIdentity.snapshot().peerID
        let oldPacket = try signed(ownID, by: rig.noiseService)
        #expect(rig.verifier.verify(oldPacket, claimedSender: ownID, level: .liveKey) != nil)

        // Keep the peer ID, so only the signing key differs.
        rig.noiseService = NoiseEncryptionService(keychain: MockKeychain())

        #expect(rig.verifier.verify(oldPacket, claimedSender: ownID, level: .liveKey) == nil)
        #expect(rig.verifier.verify(try signed(ownID, by: rig.noiseService), claimedSender: ownID, level: .liveKey) != nil)
    }

    @Test
    func sharedNicknameGetsThePeerIDSuffix() throws {
        let rig = Rig()
        let alice = Peer()
        let otherAlice = Peer()
        rig.announce(alice, nickname: "Alice")
        rig.announce(otherAlice, nickname: "Alice")

        let sender = rig.verifier.verify(try signed(alice.id, by: alice.service), claimedSender: alice.id, level: .liveKey)

        #expect(sender?.displayName == "Alice#\(alice.id.id.prefix(4))")
    }
}
