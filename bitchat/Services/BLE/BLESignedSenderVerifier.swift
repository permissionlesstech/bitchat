import BitFoundation
import Foundation

/// A claimed sender whose packet signature matches a key that we already hold
/// for that peer ID.
///
/// This is weaker than "authenticated", which in the BLE code means "proved by
/// a Noise session".
struct SignedSender {
    let peerID: PeerID
    private let resolveDisplayName: () -> String

    /// Computed on each read, because some packet types do not need a name.
    var displayName: String { resolveDisplayName() }

    init(peerID: PeerID, displayName: @escaping @autoclosure () -> String) {
        self.peerID = peerID
        self.resolveDisplayName = displayName
    }
}

/// Decides whether the claimed sender of a received packet signed it.
///
/// `senderID` is attacker-controlled, so a registry entry alone does not prove
/// identity. Every packet type that trusts its sender ID must ask here.
///
/// Call it on the engine queue. It reads the registry, the identity manager
/// and the Noise service, and never calls back into the engine.
final class BLESignedSenderVerifier {
    enum Level {
        /// Only the signing key in the peer registry counts.
        case liveKey
        /// A key saved for an earlier contact counts too. It covers peers that
        /// are not in the registry, for example after an app restart.
        case liveKeyOrSavedIdentity
    }

    private let peers: BLEPeerRegistryStore
    private let identities: SecureIdentityStateManagerProtocol
    private let localIdentity: BLELocalIdentityStateStore
    /// A panic wipe or an identity reload replaces the Noise service, so ask
    /// for the current one on every call.
    private let currentNoiseService: () -> NoiseEncryptionService?

    init(
        peers: BLEPeerRegistryStore,
        identities: SecureIdentityStateManagerProtocol,
        localIdentity: BLELocalIdentityStateStore,
        currentNoiseService: @escaping () -> NoiseEncryptionService?
    ) {
        self.peers = peers
        self.identities = identities
        self.localIdentity = localIdentity
        self.currentNoiseService = currentNoiseService
    }

    /// Returns `nil` when no accepted key of the claimed sender signed the
    /// packet.
    ///
    /// Our own packets come back through gossip sync after a relaunch. They are
    /// checked against our own key, at both levels. A packet type that does not
    /// want them must reject them itself.
    func verify(_ packet: BitchatPacket, claimedSender peerID: PeerID, level: Level) -> SignedSender? {
        guard packet.signature != nil, let noiseService = currentNoiseService() else { return nil }

        let local = localIdentity.snapshot()
        if peerID == local.peerID {
            guard noiseService.verifyPacketSignature(
                packet,
                publicKey: noiseService.getSigningPublicKeyData()
            ) else { return nil }
            return SignedSender(peerID: peerID, displayName: local.nickname)
        }

        // Try the live key first: it is one check, and it does not depend on
        // the identity already being saved.
        let peersByID = peers.snapshotByID
        if let liveKey = peersByID[peerID]?.signingPublicKey,
           noiseService.verifyPacketSignature(packet, publicKey: liveKey) {
            return SignedSender(
                peerID: peerID,
                displayName: Self.registryName(of: peerID, peers: peersByID, localIdentity: local)
                    ?? BLEPeerSenderDisplayName.anonymousNickname(for: peerID)
            )
        }

        guard level == .liveKeyOrSavedIdentity,
              let identity = savedIdentity(thatSigned: packet, claimedSender: peerID) else { return nil }
        return SignedSender(
            peerID: peerID,
            displayName: Self.registryName(of: peerID, peers: peersByID, localIdentity: local)
                ?? self.savedName(of: identity, peerID: peerID)
        )
    }

    /// The saved name of the claimed sender, if one of its saved keys signed the
    /// packet. Archived messages prefer this name over the registry name.
    func savedIdentityName(for packet: BitchatPacket, claimedSender peerID: PeerID) -> String? {
        savedIdentity(thatSigned: packet, claimedSender: peerID).map { savedName(of: $0, peerID: peerID) }
    }

    private func savedIdentity(
        thatSigned packet: BitchatPacket,
        claimedSender peerID: PeerID
    ) -> CryptographicIdentity? {
        guard let signature = packet.signature, let noiseService = currentNoiseService() else { return nil }
        let preimages = packet.signingPreimagesForVerification()
        return identities.getCryptoIdentitiesByPeerIDPrefix(peerID).first { candidate in
            guard let signingKey = candidate.signingPublicKey else { return false }
            return preimages.contains {
                noiseService.verifySignature(signature, for: $0, publicKey: signingKey)
            }
        }
    }

    private func savedName(of identity: CryptographicIdentity, peerID: PeerID) -> String {
        guard let social = identities.getSocialIdentity(for: identity.fingerprint) else {
            return BLEPeerSenderDisplayName.anonymousNickname(for: peerID)
        }
        return social.localPetname ?? social.claimedNickname
    }

    private static func registryName(
        of peerID: PeerID,
        peers: [PeerID: BLEPeerInfo],
        localIdentity: BLELocalIdentitySnapshot
    ) -> String? {
        BLEPeerSenderDisplayName.resolveKnownPeer(
            peerID: peerID,
            localPeerID: localIdentity.peerID,
            localNickname: localIdentity.nickname,
            peers: peers,
            allowConnectedUnverified: false
        )
    }
}
