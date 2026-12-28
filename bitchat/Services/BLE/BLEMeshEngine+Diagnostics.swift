import BitFoundation
import BitLogger
import Foundation

// MARK: - Mesh Diagnostics (/ping, /trace, topology map)

extension BLEMeshEngine {
    /// Sends a directed unencrypted ping probe (8-byte nonce + origin TTL).
    /// The completion fires exactly once on the main actor: with RTT/hops
    /// when the matching pong returns, or nil after the timeout window.
    func sendMeshPing(to peerID: PeerID, completion: @escaping @MainActor @Sendable (MeshPingResult?) -> Void) {
        guard let generation = capturePanicLifecycleGeneration() else {
            return
        }
        messageQueue.async { [weak self] in
            let originTTL = self?.effectiveMessageTTL ?? TransportConfig.messageTTLDefault
            guard let self,
                  self.isCurrentPanicLifecycleGeneration(generation),
                  let recipientData = peerID.toShort().routingData,
                  let payload = MeshPingPayload(
                    nonce: Data((0..<MeshPingPayload.nonceLength).map { _ in UInt8.random(in: .min ... .max) }),
                    originTTL: originTTL
                  ) else {
                self?.notifyUI { [weak self] in
                    guard let self,
                          self.isCurrentPanicLifecycleGeneration(generation) else {
                        return
                    }
                    completion(nil)
                }
                return
            }
            let nonce = payload.nonce
            let packet = BitchatPacket(
                type: MessageType.ping.rawValue,
                senderID: self.myPeerIDData,
                recipientID: recipientData,
                timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
                payload: payload.encode(),
                signature: nil,
                ttl: originTTL
            )
            let timeout = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let expired = onEngine {
                    self.meshPings.expire(nonce: nonce)
                }
                guard let expired else { return }
                self.notifyUI { [weak self] in
                    guard let self,
                          self.isCurrentPanicLifecycleGeneration(
                              expired.lifecycleGeneration
                          ) else {
                        return
                    }
                    expired.completion(nil)
                }
            }
            onEngine {
                self.meshPings.register(
                    BLEMeshPingProbe(
                        peerID: PeerID(hexData: recipientData),
                        sentAt: Date(),
                        lifecycleGeneration: generation,
                        completion: completion,
                        timeout: timeout
                    ),
                    nonce: nonce
                )
            }
            self.engineScheduler.schedule(
                after: TransportConfig.meshPingTimeoutSeconds,
                execute: timeout
            )
            self.broadcastPacket(packet)
        }
    }

    /// Answers a ping addressed to us with a pong echoing its nonce; pings
    /// addressed elsewhere are left to the generic directed-relay path.
    ///
    /// `ingressLink` is the physical BLE link (`BLEIngressLinkID`) that
    /// delivered the frame (or completed its single-layer fragment train),
    /// NOT a claimed or link-derived `PeerID`: pings are unsigned, and on an
    /// unbound link `receivedFromPeerID` is `outer.senderID`, so keying the
    /// budget on `PeerID` would let an unannounced neighbor rotate forged
    /// outer sender IDs to emit unbounded pongs (or spoof an honest neighbor's
    /// `PeerID` to drain their budget). The budget is per physical link; the
    /// pong still goes to the claimed sender (that's the protocol).
    func handleMeshPing(_ packet: BitchatPacket, ingressLink: BLEIngressLinkID?) {
        guard packet.recipientID == myPeerIDData else { return }
        guard let ingressLink else {
            SecureLogger.warning("🚫 Dropping ping without physical ingress link attribution", category: .security)
            return
        }
        let linkKey = Self.ingressLinkLogKey(ingressLink)
        guard let ping = MeshPingPayload.decode(packet.payload) else {
            SecureLogger.debug("⚠️ Malformed ping via \(linkKey)", category: .ble)
            return
        }
        let allowed = onEngine {
            meshPings.shouldRespond(toLink: ingressLink, now: ContinuousClock.now)
        }
        guard allowed else {
            if logRateLimiter.shouldLog(key: "ping-limit:\(linkKey)") {
                SecureLogger.warning("🚫 Rate-limiting pings via link \(linkKey)", category: .security)
            }
            return
        }
        let replyTTL = effectiveMessageTTL
        guard let pong = MeshPingPayload(nonce: ping.nonce, originTTL: replyTTL) else { return }
        let reply = BitchatPacket(
            type: MessageType.pong.rawValue,
            senderID: myPeerIDData,
            recipientID: packet.senderID,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: pong.encode(),
            signature: nil,
            ttl: replyTTL
        )
        broadcastPacket(reply)
    }

    private static func ingressLinkLogKey(_ link: BLEIngressLinkID) -> String {
        switch link {
        case .central(let uuid):
            return "c:\(uuid.prefix(8))…"
        case .peripheral(let uuid):
            return "p:\(uuid.prefix(8))…"
        }
    }

    /// Resolves a pong against its outstanding probe. The unguessable echoed
    /// nonce plus the sender check bind the reply to the probed peer; hops
    /// come from the pong's TTL decrements on the return path.
    func handleMeshPong(_ packet: BitchatPacket, from peerID: PeerID) {
        guard packet.recipientID == myPeerIDData else { return }
        guard let pong = MeshPingPayload.decode(packet.payload) else { return }
        let pending = onEngine {
            meshPings.resolve(nonce: pong.nonce, from: peerID)
        }
        guard let pending else { return }
        pending.timeout.cancel()
        let rttMs = Int((Date().timeIntervalSince(pending.sentAt) * 1000).rounded())
        let result = MeshPingResult(
            rttMs: max(0, rttMs),
            hops: MeshPingPayload.hopCount(originTTL: pong.originTTL, receivedTTL: packet.ttl)
        )
        notifyUI { [weak self] in
            guard let self,
                  self.isCurrentPanicLifecycleGeneration(
                      pending.lifecycleGeneration
                  ) else {
                return
            }
            pending.completion(result)
        }
    }

    /// Estimated intermediate hops toward `peerID`, BFS over gossiped
    /// bidirectionally-confirmed neighbor claims ([] = direct, nil = none).
    func computeMeshPath(to peerID: PeerID) -> [PeerID]? {
        refreshLocalTopology()
        // Diagnostics estimate the physical topology path regardless of
        // whether every hop has been observed speaking v2.
        if let route = meshTopology.computeRoute(
            from: myPeerIDData,
            to: routingData(for: peerID),
            maxHops: TransportConfig.bleSourceRouteMaxIntermediateHops
        ) {
            return route.compactMap { PeerID(routingData: $0) }
        }
        // Confirmed claims can lag a brand-new link (the peer's next announce
        // hasn't arrived yet); a live direct connection is still a known path.
        return isPeerConnected(peerID) ? [] : nil
    }

    /// Mesh graph for the topology map. Edges are advisory: announces cap
    /// neighbor lists at 10, so an edge claimed by either endpoint counts.
    func currentMeshTopology() -> MeshTopologySnapshot? {
        refreshLocalTopology()
        let claims = meshTopology.adjacencySnapshot()
        var nodes = Set<PeerID>()
        var edges = Set<MeshTopologyEdge>()
        for (source, neighbors) in claims {
            guard let sourcePeer = PeerID(routingData: source) else { continue }
            nodes.insert(sourcePeer)
            for neighborData in neighbors {
                guard let neighborPeer = PeerID(routingData: neighborData),
                      neighborPeer != sourcePeer else { continue }
                nodes.insert(neighborPeer)
                edges.insert(MeshTopologyEdge(sourcePeer, neighborPeer))
            }
        }
        nodes.insert(myPeerID)
        return MeshTopologySnapshot(
            localPeerID: myPeerID,
            nodes: nodes.sorted(),
            edges: edges.sorted { ($0.a, $0.b) < ($1.a, $1.b) }
        )
    }

    func forwardAlongRouteIfNeeded(_ packet: BitchatPacket) -> Bool {
        let myRoutingData = routingData(for: myPeerID) ?? (myPeerIDData.isEmpty ? nil : myPeerIDData)
        let plan = BLERouteForwardingPolicy.plan(
            for: packet,
            localPeerID: myPeerID,
            localRoutingData: myRoutingData,
            routingPeer: routingPeer(from:),
            isPeerConnected: isPeerConnected(_:)
        )

        if let forwardPacket = plan.forwardPacket, let nextHop = plan.nextHop {
            SecureLogger.debug(
                "🧭 Route forward type=\(Self.packetTypeLabel(packet.type)) src=\(PeerID(hexData: packet.senderID).id.prefix(8))… dst=\(Self.recipientLabel(packet.recipientID)) nextHop=\(nextHop.id.prefix(8))… ttl=\(packet.ttl)->\(forwardPacket.ttl)",
                category: .ble
            )
            sendPacketDirected(forwardPacket, to: nextHop, isLocallyOriginated: false)
        } else if plan.shouldSuppressFloodRelay, let route = packet.route, !route.isEmpty {
            SecureLogger.debug(
                "🧭 Route suppress-flood type=\(Self.packetTypeLabel(packet.type)) src=\(PeerID(hexData: packet.senderID).id.prefix(8))… dst=\(Self.recipientLabel(packet.recipientID)) hops=\(route.count)",
                category: .ble
            )
        }

        return plan.shouldSuppressFloodRelay
    }
}
