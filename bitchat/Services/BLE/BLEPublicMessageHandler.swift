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
    /// Current time source.
    let now: () -> Date
    /// Returns the sender if the claimed peer signed the packet, else `nil`.
    let verifySignedSender: (_ packet: BitchatPacket, _ peerID: PeerID) -> SignedSender?
    /// Tracks the broadcast message packet for gossip sync.
    let trackPacketSeen: (BitchatPacket) -> Void
    /// Resolves and consumes the original message ID for our own re-broadcast.
    let takeSelfBroadcastMessageID: (BitchatPacket) -> String?
    /// Delivers `.publicMessageReceived` to the UI as one main-actor hop.
    let deliverPublicMessage: (
        _ peerID: PeerID,
        _ nickname: String,
        _ content: String,
        _ timestamp: Date,
        _ messageID: String?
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

        // Public messages are always signed by their sender, and `senderID` is
        // attacker-controlled.
        guard let sender = env.verifySignedSender(packet, peerID) else {
            SecureLogger.warning("🚫 Dropping public message with missing/invalid signature for claimed sender \(peerID.id.prefix(8))…", category: .security)
            return false
        }
        let senderNickname = sender.displayName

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
        env.deliverPublicMessage(peerID, senderNickname, content, ts, messageID)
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
