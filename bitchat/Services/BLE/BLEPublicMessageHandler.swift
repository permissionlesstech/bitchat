import BitFoundation
import BitLogger
import Foundation

/// Narrow environment for `BLEPublicMessageHandler`.
///
/// All queue hops (collections registry reads, BLE-queue link-state reads,
/// main-actor UI notification) live inside the closures supplied by
/// `BLEService`, keeping the handler queue-agnostic and synchronously testable.
struct BLEPublicMessageHandlerEnvironment {
    /// Local peer identity at the time the message is handled.
    let localPeerID: () -> PeerID
    /// Local Ed25519 signing public key used to authenticate self-authored sync replays.
    let localSigningPublicKey: () -> Data?
    /// Local nickname used for sender resolution and collision checks.
    let localNickname: () -> String
    /// Current time source.
    let now: () -> Date
    /// Snapshot of known peers keyed by ID (registry read).
    let peersSnapshot: () -> [PeerID: BLEPeerInfo]
    /// Verifies a packet's signature against a known signing public key.
    let verifyPacketSignature: (_ packet: BitchatPacket, _ signingPublicKey: Data) -> Bool
    /// Resolves a display name from a verified packet signature for peers missing from the registry.
    let signedSenderDisplayName: (_ packet: BitchatPacket, _ peerID: PeerID) -> String?
    /// Tracks the broadcast message packet for gossip sync.
    let trackPacketSeen: (BitchatPacket) -> Void
    /// Resolves and consumes the original message ID for our own re-broadcast.
    let takeSelfBroadcastMessageID: (BitchatPacket) -> String?
    /// Delivers `.publicMessageReceived` to the UI as one main-actor hop.
    /// `radioCopyTag` is the tag of the authenticated packet.
    let deliverPublicMessage: (
        _ peerID: PeerID,
        _ nickname: String,
        _ content: String,
        _ timestamp: Date,
        _ messageID: String?,
        _ radioCopyTag: String?
    ) -> Void
}

/// Orchestrates inbound public (broadcast) messages: freshness/self-echo
/// policy, sender display-name resolution, gossip tracking, payload decoding,
/// and UI delivery.
final class BLEPublicMessageHandler {
    private static let maxDeliveredPayloadBytes = Int(UInt16.max)

    private let environment: BLEPublicMessageHandlerEnvironment

    init(environment: BLEPublicMessageHandlerEnvironment) {
        self.environment = environment
    }

    @discardableResult
    func handle(_ packet: BitchatPacket, from peerID: PeerID) -> Bool {
        let env = environment
        let now = env.now()
        let messageDecision = BLEPublicMessagePolicy.evaluate(
            packet: packet,
            from: peerID,
            localPeerID: env.localPeerID(),
            now: now
        )

        let messagePolicy: BLEPublicMessageAcceptance
        switch messageDecision {
        case .accept(let acceptance):
            messagePolicy = acceptance
        case .reject(.selfEcho):
            return false
        case .reject(.staleBroadcast(let ageSeconds)):
            SecureLogger.debug("⏰ Ignoring stale broadcast message from \(peerID.id.prefix(8))… (age: \(ageSeconds)s)", category: .ble)
            return false
        }

        // Snapshot peers to avoid concurrent mutation while iterating during nickname collision checks.
        let peersSnapshot = env.peersSnapshot()

        // Public messages are always signed by their sender. `senderID` is
        // attacker-controlled, so registry membership alone is NOT proof of
        // identity — a peer in the registry as "verified" could be impersonated
        // by anyone spoofing their senderID. Require a valid packet signature
        // from the claimed sender (our own echoes are exempt; they are matched
        // by self-broadcast tracking below).
        //
        // Verify against the signing key already in the (synchronously-updated)
        // peer registry first: identity-cache persistence is asynchronous, so a
        // message arriving right after a verified announce would otherwise be
        // dropped because `signedSenderDisplayName` only searches the persisted
        // cache. Fall back to that persisted-identity lookup for peers not (yet)
        // in the registry.
        let isSelf = peerID == env.localPeerID()
        let verifiedSelf = isSelf
            && (env.localSigningPublicKey().map { env.verifyPacketSignature(packet, $0) } ?? false)
        let registrySigningKey = peersSnapshot[peerID]?.signingPublicKey
        let verifiedViaRegistry = !isSelf
            && (registrySigningKey.map { env.verifyPacketSignature(packet, $0) } ?? false)
        let signedDisplayName = (isSelf || verifiedViaRegistry) ? nil : env.signedSenderDisplayName(packet, peerID)
        guard verifiedSelf || verifiedViaRegistry || signedDisplayName != nil else {
            SecureLogger.warning("🚫 Dropping public message with missing/invalid signature for claimed sender \(peerID.id.prefix(8))…", category: .security)
            return false
        }

        // Authenticity is established; prefer the registry's collision-resolved
        // display name, then the signature-derived name.
        guard let senderNickname = BLEPeerSenderDisplayName.resolveKnownPeer(
            peerID: peerID,
            localPeerID: env.localPeerID(),
            localNickname: env.localNickname(),
            peers: peersSnapshot,
            allowConnectedUnverified: false
        ) ?? signedDisplayName else {
            SecureLogger.warning("🚫 Dropping public message from unknown peer \(peerID.id.prefix(8))…", category: .security)
            return false
        }

        if messagePolicy.shouldTrackForSync {
            env.trackPacketSeen(packet)
        }

        // Both platforms send public messages as v1 frames, whose payload
        // tops out at 65,535 bytes. The decode cap leaves headroom above
        // that for relaying, but the timeline keeps messages by count and
        // its length check counts characters (a combining-mark run is one),
        // so nothing larger than a v1 frame is delivered.
        guard packet.payload.count <= Self.maxDeliveredPayloadBytes else {
            SecureLogger.warning("🚫 Dropping \(packet.payload.count)-byte public message from \(peerID.id.prefix(8))…: larger than a v1 frame", category: .security)
            return false
        }

        guard let content = String(data: packet.payload, encoding: .utf8) else {
            SecureLogger.error("❌ Failed to decode message payload as UTF-8", category: .ble)
            return false
        }
        SecureLogger.debug("💬 [\(senderNickname)] TTL:\(packet.ttl) chars=\(content.count) bytes=\(packet.payload.count)", category: .ble)

        let ts = Date(timeIntervalSince1970: Double(packet.timestamp) / 1000)
        let messageID: String?
        if peerID == env.localPeerID() {
            messageID = env.takeSelfBroadcastMessageID(packet)
        } else {
            // The wire carries no message ID; derive the stable one every
            // device agrees on so bridged copies dedup against the radio copy.
            messageID = MeshMessageIdentity.stableID(
                senderIDHex: peerID.id,
                timestampMs: packet.timestamp,
                content: content
            )
        }
        // The bridge knows a bridged copy of this message by the packet's
        // tag. The tag goes with the message: the main actor can take the
        // delivery long after this, and many packets later, so a tag kept
        // here for it to ask for could be gone by then.
        let radioCopyTag = packet.signature.flatMap(MeshMessageIdentity.radioCopyTag(signature:))
        env.deliverPublicMessage(peerID, senderNickname, content, ts, messageID, radioCopyTag)
        return true
    }
}


// MARK: - Public Message Acceptance Policy

struct BLEPublicMessageAcceptance: Equatable {
    let shouldTrackForSync: Bool
}

enum BLEPublicMessageRejection: Equatable {
    case selfEcho
    case staleBroadcast(ageSeconds: Double)
}

enum BLEPublicMessageDecision: Equatable {
    case accept(BLEPublicMessageAcceptance)
    case reject(BLEPublicMessageRejection)
}

enum BLEPublicMessagePolicy {
    static func evaluate(
        packet: BitchatPacket,
        from peerID: PeerID,
        localPeerID: PeerID,
        now: Date
    ) -> BLEPublicMessageDecision {
        if peerID == localPeerID && !(packet.isRSR && packet.ttl == 0) {
            return .reject(.selfEcho)
        }

        let isBroadcast = BLEPacketFreshnessPolicy.isBroadcastRecipient(packet.recipientID)
        if isBroadcast,
           BLEPacketFreshnessPolicy.isStale(
               timestampMilliseconds: packet.timestamp,
               now: now,
               maxAgeSeconds: TransportConfig.syncPublicMessageMaxAgeSeconds
           ) {
            return .reject(.staleBroadcast(ageSeconds: BLEPacketFreshnessPolicy.ageSeconds(
                timestampMilliseconds: packet.timestamp,
                now: now
            )))
        }

        return .accept(BLEPublicMessageAcceptance(
            shouldTrackForSync: isBroadcast && packet.type == MessageType.message.rawValue
        ))
    }
}
