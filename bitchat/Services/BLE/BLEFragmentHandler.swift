import BitFoundation
import BitLogger
import Foundation

/// Narrow environment for `BLEFragmentHandler`.
///
/// All queue hops (the message-queue entry hop and the collections barrier
/// around the assembly buffer) live on the `BLEService` side — the entry hop
/// in `BLEService.handleFragment`, the barrier inside the supplied closures —
/// keeping the handler queue-agnostic and synchronously testable.
struct BLEFragmentHandlerEnvironment {
    static let defaultMaxSyncResponseLifetime: TimeInterval = 300.0

    /// Local peer identity at the time the fragment is handled.
    let localPeerID: () -> PeerID
    /// Tracks broadcast fragments for gossip sync.
    let trackPacketSeen: (BitchatPacket) -> Void
    /// Appends the fragment to the assembly buffer (collections barrier write).
    let appendFragment: (BLEFragmentHeader) -> BLEFragmentAssemblyBuffer.AppendResult
    /// Ingress acceptance check for the reassembled inner packet.
    let isAcceptedIngressPayload: (_ packet: BitchatPacket, _ validationPeerID: PeerID, _ assemblyStartedAt: Date?) -> Bool
    /// Re-enters the receive pipeline with the reassembled packet (TTL already zeroed).
    let processReassembledPacket: (_ packet: BitchatPacket, _ from: PeerID) -> Void
    /// Purges cached gossip fragments for a broadcast stream whose completed reassembly is corrupt or forged.
    let purgeCorruptedBroadcastStream: (BLEFragmentKey) -> Void
    /// Clock used to bound cooperative multi-peer RSR responder prevalidation lifetimes.
    let now: () -> Date
    /// Maximum total lifetime of a solicited unicast sync response stream.
    let maxSyncResponseLifetime: TimeInterval
    /// Checks whether a bound RSR responder has an active sync window when its chunk arrives.
    let isValidSyncResponder: ((PeerID) -> Bool)?
    /// Validates a reassembled RSR inner packet whose bound responder was authorized on chunk arrival.
    let isAcceptedPrevalidatedRSRPayload: ((_ packet: BitchatPacket, _ validationPeerID: PeerID) -> Bool)?

    init(
        localPeerID: @escaping () -> PeerID,
        trackPacketSeen: @escaping (BitchatPacket) -> Void,
        appendFragment: @escaping (BLEFragmentHeader) -> BLEFragmentAssemblyBuffer.AppendResult,
        isAcceptedIngressPayload: @escaping (_ packet: BitchatPacket, _ validationPeerID: PeerID, _ assemblyStartedAt: Date?) -> Bool,
        processReassembledPacket: @escaping (_ packet: BitchatPacket, _ from: PeerID) -> Void,
        purgeCorruptedBroadcastStream: @escaping (BLEFragmentKey) -> Void = { _ in },
        now: @escaping () -> Date = { Date() },
        maxSyncResponseLifetime: TimeInterval = Self.defaultMaxSyncResponseLifetime,
        isValidSyncResponder: ((PeerID) -> Bool)? = nil,
        isAcceptedPrevalidatedRSRPayload: ((_ packet: BitchatPacket, _ validationPeerID: PeerID) -> Bool)? = nil
    ) {
        self.localPeerID = localPeerID
        self.trackPacketSeen = trackPacketSeen
        self.appendFragment = appendFragment
        self.isAcceptedIngressPayload = isAcceptedIngressPayload
        self.processReassembledPacket = processReassembledPacket
        self.purgeCorruptedBroadcastStream = purgeCorruptedBroadcastStream
        self.now = now
        self.maxSyncResponseLifetime = maxSyncResponseLifetime
        self.isValidSyncResponder = isValidSyncResponder
        self.isAcceptedPrevalidatedRSRPayload = isAcceptedPrevalidatedRSRPayload
    }
}

/// Orchestrates inbound fragments: self-fragment suppression, gossip tracking,
/// assembly-buffer appends, and reassembled-packet validation and re-injection
/// into the receive pipeline.
final class BLEFragmentHandler {
    /// Maximum in-flight reassembly duration (`5 min`) credited when checking
    /// non-RSR past-timestamp skew on a completed multi-fragment packet,
    /// covering 1 MiB transfers and `fragmentIdFilter` stalled-stream recovery
    /// without accepting packets that were already stale when chunk 0 arrived.
    static let maxReassemblyDurationAllowanceMs: UInt64 = 300_000

    static func effectiveValidationNowMs(
        for packet: BitchatPacket,
        assemblyStartedAt: Date?,
        nowMs: UInt64
    ) -> UInt64 {
        guard !packet.isRSR, let assemblyStartedAt else {
            return nowMs
        }
        let startedAtMs = UInt64(max(0, assemblyStartedAt.timeIntervalSince1970) * 1000)
        let earliestReferenceMs = nowMs > maxReassemblyDurationAllowanceMs
            ? nowMs - maxReassemblyDurationAllowanceMs
            : 0
        let effectiveStartMs = min(nowMs, max(startedAtMs, earliestReferenceMs))
        return min(max(packet.timestamp, effectiveStartMs), nowMs)
    }

    private let environment: BLEFragmentHandlerEnvironment

    init(environment: BLEFragmentHandlerEnvironment) {
        self.environment = environment
    }

    @discardableResult
    func handle(
        _ packet: BitchatPacket,
        from peerID: PeerID,
        boundPeerID: PeerID? = nil
    ) -> Bool {
        let env = environment
        // Only a bound link can establish an RSR responder; on an unbound link
        // the fragment's claimed senderID must not authorize a third-party
        // reassembled inner packet.
        let rsrResponder = packet.isRSR ? boundPeerID : nil
        guard let header = BLEFragmentHeader(packet: packet, rsrResponder: rsrResponder) else { return false }

        // Fragments are already MTU-sized and never carry another fragment;
        // rejecting nested fragments prevents recursive reassembly, stops
        // multi-hop REQUEST_SYNC tunneling inside an outer fragment, and
        // preserves outer link attribution on single-layer reinjection.
        if header.originalType == MessageType.fragment.rawValue {
            SecureLogger.warning("🚫 Dropping nested fragment claiming originalType=fragment from \(peerID.id.prefix(8))…", category: .security)
            return false
        }

        let isRequestSync = header.originalType == MessageType.requestSync.rawValue

        // REQUEST_SYNC is strictly link-local (ttl == 0, never RSR). Reject
        // relayed or RSR fragments before assembly so a multi-hop relay cannot
        // zero TTL on reassembly and trigger a gossip replay, while preserving
        // legitimate link-local fragmented REQUEST_SYNC packets.
        if isRequestSync && (packet.ttl != 0 || packet.isRSR) {
            SecureLogger.warning("🚫 Dropping relayed/RSR fragmented REQUEST_SYNC (ttl=\(packet.ttl), isRSR=\(packet.isRSR)) from \(peerID.id.prefix(8))…", category: .security)
            return false
        }

        if !header.isBroadcastFragment,
           let recipientID = packet.recipientID,
           PeerID(hexData: recipientID) != env.localPeerID() {
            if isRequestSync {
                SecureLogger.warning("🚫 Dropping foreign-directed fragmented REQUEST_SYNC from \(peerID.id.prefix(8))…", category: .security)
                return false
            }
            // Foreign-directed outer fragments remain relayable across intermediate
            // hops without consuming local reassembly memory or locally delivering
            // inner broadcast packets wrapped in directed outer headers.
            return true
        }

        // Sync replay legitimately hands us our own fragments back (the RSR
        // ttl=0 restore path): after a relaunch the fragment store starts
        // empty, so our sync filter doesn't cover them and peers re-offer
        // them. Record them as seen — the next round's filter then covers
        // them and the redelivery stops — but skip assembly: we authored
        // the original, there is nothing to reassemble.
        if peerID == env.localPeerID() {
            if header.isBroadcastFragment && !isRequestSync {
                env.trackPacketSeen(packet)
            }
            return true
        }

        // Keep broadcast sync tracking and mesh relay independent of local
        // first-wins storage rejection so an injected conflicting fragment
        // cannot suppress honest downstream copies or REQUEST_SYNC recovery.
        if header.isBroadcastFragment && !isRequestSync {
            env.trackPacketSeen(packet)
        }

        let headerToAppend: BLEFragmentHeader
        if let responder = header.rsrResponder,
           SyncTypeFlags.isGossipServedPayloadType(header.originalType),
           let isValidSyncResponder = env.isValidSyncResponder {
            headerToAppend = BLEFragmentHeader(
                key: header.key,
                index: header.index,
                total: header.total,
                originalType: header.originalType,
                fragmentData: header.fragmentData,
                isBroadcastFragment: header.isBroadcastFragment,
                isRSR: header.isRSR,
                rsrResponders: header.rsrResponders,
                rsrResponderAuthorized: isValidSyncResponder(responder)
            )
        } else {
            headerToAppend = header
        }

        let assemblyResult = env.appendFragment(headerToAppend)

        logFragmentAssemblyResult(assemblyResult)

        switch assemblyResult {
        case .oversized, .mismatched, .stored:
            return true
        case let .complete(completedHeader, reassembled, _):
            let purgeCorruptedBroadcastIfNeeded = {
                if completedHeader.isBroadcastFragment {
                    env.purgeCorruptedBroadcastStream(completedHeader.key)
                }
            }
            // Decode the original packet bytes we reassembled, so flags/compression are preserved
            guard var originalPacket = BinaryProtocol.decode(reassembled) else {
                purgeCorruptedBroadcastIfNeeded()
                SecureLogger.error("❌ Failed to decode reassembled packet (type=\(completedHeader.originalType), total=\(completedHeader.total))", category: .ble)
                return false
            }

            // Fragments served via gossip sync carry `isRSR` on every outer
            // fragment envelope; propagate that onto the reassembled inner
            // packet so ingress validation accepts older synced payloads
            // against the active REQUEST_SYNC responder(s) rather than the
            // original inner author. Conversely, a fragment train without
            // outer `isRSR` on every chunk must not smuggle a packet whose
            // mutable inner `isRSR` flag was flipped.
            if completedHeader.isRSR {
                originalPacket.isRSR = true
            } else if originalPacket.isRSR {
                purgeCorruptedBroadcastIfNeeded()
                SecureLogger.warning(
                    "🚫 Dropping reassembled inner-RSR packet id=\(completedHeader.idLogString) without outer RSR on all fragments",
                    category: .security
                )
                return false
            }

            // Reassembled packet validation. Both platforms' fragmenters copy
            // the inner type into every fragment, and the assembly was sized
            // for that claim, so a packet of any other type is forged.
            let linkPeerID = boundPeerID ?? peerID
            if originalPacket.type != completedHeader.originalType {
                purgeCorruptedBroadcastIfNeeded()
                SecureLogger.warning(
                    "🚫 Reassembled packet id=\(completedHeader.idLogString) is type \(originalPacket.type), fragments claimed \(completedHeader.originalType)",
                    category: .security
                )
                return false
            }

            if originalPacket.type == MessageType.requestSync.rawValue {
                guard isAcceptedReassembledRequestSync(
                    originalPacket,
                    from: linkPeerID,
                    localPeerID: env.localPeerID()
                ) else {
                    SecureLogger.warning("🚫 Dropping invalid reassembled REQUEST_SYNC from \(peerID.id.prefix(8))…", category: .security)
                    return false
                }
            }

            // Reject non-RSR self-authored inner packets wrapped in foreign-sender
            // outer fragments before zeroing `ttl = 0`, matching single-frame
            // `BLEIngressLinkRegistry.packetContext` self-loopback filtering.
            let innerSender = PeerID(hexData: originalPacket.senderID)
            if innerSender == env.localPeerID(), !originalPacket.isRSR {
                SecureLogger.warning(
                    "🚫 Dropping non-RSR reassembled self-loopback packet id=\(completedHeader.idLogString)",
                    category: .security
                )
                return false
            }

            // Only an assembly whose every chunk arrived with outer
            // `isRSR` over a bound link establishes
            // `completedHeader.rsrResponders`; unbound links and
            // mixed-origin trains fall back to `innerSender`, matching
            // single-frame ingress and never trusting the fragment
            // header's claimed sender.
            let usesBoundResponders = originalPacket.isRSR && !completedHeader.rsrResponders.isEmpty
            let validationPeers: [PeerID] = usesBoundResponders
                ? completedHeader.rsrResponders
                : [innerSender]
            let completionNow = env.now()
            guard validationPeers.allSatisfy({ responder in
                if usesBoundResponders,
                   let prevalidatedCheck = env.isAcceptedPrevalidatedRSRPayload,
                   let prevalidatedAt = completedHeader.prevalidatedRSRResponders[responder],
                   completionNow.timeIntervalSince(prevalidatedAt) <= env.maxSyncResponseLifetime {
                    return prevalidatedCheck(originalPacket, responder)
                }
                return env.isAcceptedIngressPayload(originalPacket, responder, completedHeader.assemblyStartedAt)
            }) else {
                return false
            }
            // A reassembled packet for another peer is not this node's to
            // process. The fragments relay on their own; the inner packet
            // has no hops left from here. Taking it into the receive path
            // would only mark it as seen, and this node would then drop the
            // same packet arriving whole, without relaying it.
            if let innerRecipient = originalPacket.recipientID,
               !BLEPacketFreshnessPolicy.isBroadcastRecipient(innerRecipient),
               PeerID(hexData: innerRecipient) != env.localPeerID() {
                return true
            }
            SecureLogger.debug("✅ Reassembled packet id=\(completedHeader.idLogString) type=\(BLEMeshEngine.packetTypeLabel(originalPacket.type)) bytes=\(reassembled.count)", category: .ble)
            originalPacket.ttl = 0
            env.processReassembledPacket(originalPacket, linkPeerID)
            return true
        }
    }

    private func isAcceptedReassembledRequestSync(
        _ packet: BitchatPacket,
        from directPeerID: PeerID,
        localPeerID: PeerID
    ) -> Bool {
        guard packet.ttl == 0,
              !packet.isRSR,
              PeerID(hexData: packet.senderID) == directPeerID else {
            return false
        }
        if let recipientID = packet.recipientID,
           !BLEPacketFreshnessPolicy.isBroadcastRecipient(recipientID),
           PeerID(hexData: recipientID) != localPeerID {
            return false
        }
        return true
    }

    private func logFragmentAssemblyResult(_ result: BLEFragmentAssemblyBuffer.AppendResult) {
        func logStartedIfNeeded(header: BLEFragmentHeader, started: Bool) {
            if started {
                SecureLogger.debug("📦 Started fragment assembly id=\(header.idLogString) total=\(header.total)", category: .ble)
            }
        }

        switch result {
        case let .stored(header, started):
            logStartedIfNeeded(header: header, started: started)
            SecureLogger.debug("📦 Fragment \(header.index + 1)/\(header.total) (len=\(header.fragmentData.count)) for id=\(header.idLogString)", category: .ble)

        case let .complete(header, _, started):
            logStartedIfNeeded(header: header, started: started)
            SecureLogger.debug("📦 Fragment \(header.index + 1)/\(header.total) (len=\(header.fragmentData.count)) for id=\(header.idLogString)", category: .ble)

        case let .oversized(header, projectedSize, limit):
            SecureLogger.warning(
                "🚫 Dropping oversized fragment for id=\(header.idLogString) (\(projectedSize) bytes > \(limit)). Type=\(header.originalType) Index=\(header.index)/\(header.total)",
                category: .security
            )

        case let .mismatched(header, expectedTotal, expectedOriginalType):
            SecureLogger.warning(
                "🚫 Dropping mismatched fragment for id=\(header.idLogString): got total=\(header.total) type=\(header.originalType), expected total=\(expectedTotal) type=\(expectedOriginalType)",
                category: .security
            )
        }
    }
}
