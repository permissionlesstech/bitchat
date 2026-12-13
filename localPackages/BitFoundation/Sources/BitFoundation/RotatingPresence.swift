import Foundation
public import CryptoKit

/// One authenticated generation's direct-link presence offer. No private key
/// or pairwise secret survives the construction of the two directional tags.
public struct RotatingPresence: Sendable {
    public static let bindingLength = 76
    public let epoch: UInt32
    public let outgoing: BitchatPacket
    private let binding: Data
    private let remoteStatic: Data
    private let signingKey: Data
    private let remoteAlias: Data
    private let expectedTag: Data

    public static func binding(
        local: Curve25519.KeyAgreement.PrivateKey,
        signing: Curve25519.Signing.PrivateKey,
        at date: Date
    ) throws -> Data {
        let epoch = PeerIDRotation.epoch(at: date)
        let alias = PeerIDRotation.currentPeerID(noiseStaticPrivateKey: local.rawRepresentation, at: date)
        let message = PeerIDRotation.bindingMessage(
            epoch: epoch, peerID: alias, noiseStaticPublicKey: local.publicKey.rawRepresentation
        )
        let signature = try signing.signature(for: message)
        return withUnsafeBytes(of: epoch.bigEndian) { Data($0) } + alias + signature
    }

    /// Call only with keys from the same authenticated Noise generation.
    public init?(
        binding: Data,
        remoteStatic: Data,
        signingKey: Data,
        local: Curve25519.KeyAgreement.PrivateKey,
        at date: Date
    ) {
        guard binding.count == Self.bindingLength,
              let epoch: UInt32 = binding.prefix(4).readBigEndian(),
              PeerIDRotation.candidateEpochs(around: date).contains(epoch),
              let signing = try? Curve25519.Signing.PublicKey(rawRepresentation: signingKey),
              let remote = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: remoteStatic) else {
            return nil
        }
        let alias = Data(binding.dropFirst(4).prefix(8))
        let message = PeerIDRotation.bindingMessage(
            epoch: epoch, peerID: alias, noiseStaticPublicKey: remoteStatic
        )
        guard signing.isValidSignature(binding.suffix(64), for: message),
              let shared = try? local.sharedSecretFromKeyAgreement(with: remote) else { return nil }
        let key = PeerIDRotation.recognitionKey(sharedSecret: shared.withUnsafeBytes { Data($0) })
        let localPublic = local.publicKey.rawRepresentation
        let localAlias = PeerIDRotation.currentPeerID(noiseStaticPrivateKey: local.rawRepresentation, at: date)
        let current = PeerIDRotation.epoch(at: date)
        let tag = PeerIDRotation.recognitionTag(
            recognitionKey: key, epoch: current, senderStaticPublicKey: localPublic,
            recipientStaticPublicKey: remoteStatic, peerID: localAlias
        )
        guard let payload = AnnounceV2Packet(
            epoch: current, tagBlock: PeerIDRotation.tagBlock(tags: [tag]), capabilities: .peerIDRotation
        ).encode() else { return nil }
        self.binding = binding
        self.remoteStatic = remoteStatic
        self.signingKey = signingKey
        self.epoch = epoch
        self.remoteAlias = alias
        self.expectedTag = PeerIDRotation.recognitionTag(
            recognitionKey: key, epoch: epoch, senderStaticPublicKey: remoteStatic,
            recipientStaticPublicKey: localPublic, peerID: alias
        )
        self.outgoing = BitchatPacket(
            type: MessageType.announceV2.rawValue, senderID: localAlias, recipientID: nil,
            timestamp: UInt64(max(0, date.timeIntervalSince1970) * 1000), payload: payload, signature: nil, ttl: 1
        )
    }

    /// Derive a fresh local tag when our clock advances after the peer's.
    /// Recheck the peer proof and skew window. Never persist this record.
    public func refreshed(local: Curve25519.KeyAgreement.PrivateKey, at date: Date) -> Self? {
        Self(binding: binding, remoteStatic: remoteStatic, signingKey: signingKey, local: local, at: date)
    }

    public func matches(_ packet: BitchatPacket, at date: Date) -> Bool {
        guard packet.version == 1, packet.type == MessageType.announceV2.rawValue, packet.ttl == 1,
              packet.recipientID == nil, packet.signature == nil, packet.route == nil, !packet.isRSR,
              packet.senderID == remoteAlias, packet.timestamp / 3_600_000 == UInt64(epoch),
              PeerIDRotation.candidateEpochs(around: date).contains(epoch),
              packet.payload.count == 76,
              let hint = AnnounceV2Packet.decode(from: packet.payload), hint.epoch == epoch,
              hint.capabilities == .peerIDRotation, hint.bridgeGeohash == nil,
              let slots = PeerIDRotation.tags(fromBlock: hint.tagBlock) else { return false }
        var found = false
        for slot in slots where PeerIDRotation.constantTimeEquals(slot, expectedTag) {
            found = true
        }
        return found
    }
}
