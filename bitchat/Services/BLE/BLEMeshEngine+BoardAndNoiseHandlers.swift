import BitFoundation
import BitLogger
import CoreBluetooth
import Foundation

extension BLEMeshEngine {
    // MARK: - Board (geohash bulletin board)

    /// Validates and stores an incoming board post or tombstone. Returns
    /// whether the packet is worth relaying onward.
    func handleBoardPost(_ packet: BitchatPacket, from peerID: PeerID) -> Bool {
        guard let wire = BoardWire.decode(from: packet.payload) else {
            SecureLogger.warning("⚠️ Malformed board packet from \(peerID.id.prefix(8))…", category: .ble)
            return false
        }
        // Posts are self-authenticating: the payload embeds the author's
        // Ed25519 key and signature, so verification does not depend on the
        // author still being around to announce.
        guard wire.verifySignature() else {
            if logRateLimiter.shouldLog(key: "board-sig:\(peerID.id)") {
                SecureLogger.warning("🚫 Dropping board packet with invalid signature from \(peerID.id.prefix(8))…", category: .security)
            }
            return false
        }
        switch boardStore.ingest(wire, packet: packet) {
        case .accepted, .duplicate:
            return true
        case .rejected:
            return false
        }
    }

    /// Broadcasts a pre-signed board payload (post or tombstone) built by the
    /// board manager, and ingests it locally so it shows up on our own board
    /// and joins gossip sync immediately.
    func sendBoardPayload(_ payload: Data) {
        guard let wire = BoardWire.decode(from: payload), wire.verifySignature() else {
            SecureLogger.error("❌ Refusing to send invalid board payload", category: .ble)
            return
        }
        messageQueue.async { [weak self] in
            guard let self,
                  let signedPacket = self.buildSignedBroadcastPacket(
                    type: .boardPost,
                    payload: payload,
                    logLabel: "board packet"
                  ) else { return }
            self.markSelfBroadcastProcessed(signedPacket)
            self.boardStore.ingest(wire, packet: signedPacket)
            self.broadcastPacket(signedPacket)
        }
    }

    // Handle REQUEST_SYNC: decode payload and respond with missing packets via sync manager
    @discardableResult
    func handleRequestSync(_ packet: BitchatPacket, from peerID: PeerID) -> Bool {
        // REQUEST_SYNC is link-local by design (always sent with ttl 0): a
        // nonzero TTL means a crafted or relayed request, and answering one
        // would let a single small packet fan a full store replay out of
        // every node it reaches.
        guard packet.ttl == 0 else {
            if logRateLimiter.shouldLog(key: "sync-ttl:\(peerID.id)") {
                SecureLogger.warning("🚫 Dropping REQUEST_SYNC with nonzero TTL from \(peerID.id.prefix(8))…", category: .security)
            }
            return false
        }
        // A response can replay the entire gossip store, so require proof the
        // requester owns the claimed sender ID: the request must verify
        // against the signing key from that peer's announce.
        let signingKey = peerRegistry.info(for: peerID)?.signingPublicKey
        guard let signingKey, noiseService.verifyPacketSignature(packet, publicKey: signingKey) else {
            if logRateLimiter.shouldLog(key: "sync-sig:\(peerID.id)") {
                SecureLogger.warning("🚫 Dropping REQUEST_SYNC without verifiable signature from \(peerID.id.prefix(8))…", category: .security)
            }
            return false
        }
        guard let req = RequestSyncPacket.decode(from: packet.payload) else {
            SecureLogger.warning("⚠️ Malformed REQUEST_SYNC from \(peerID.id.prefix(8))…", category: .ble)
            return false
        }
        gossipSyncManager?.handleRequestSync(from: peerID, request: req)
        return true
    }
    
    // Mention parsing moved to ChatViewModel
    
    func handleMessage(_ packet: BitchatPacket, from peerID: PeerID) -> Bool {
        publicMessageHandler.handle(packet, from: peerID)
    }

    /// Builds the public-message handler environment. All queue hops stay here
    /// so `BLEPublicMessageHandler` remains queue-agnostic and synchronously
    /// testable.
    func makePublicMessageHandlerEnvironment() -> BLEPublicMessageHandlerEnvironment {
        BLEPublicMessageHandlerEnvironment(
            localPeerID: { [weak self] in
                self?.myPeerID ?? PeerID(str: "")
            },
            localSigningPublicKey: { [weak self] in
                self?.noiseService.getSigningPublicKeyData()
            },
            localNickname: { [weak self] in
                self?.myNickname ?? ""
            },
            now: { Date() },
            peersSnapshot: { [weak self] in
                guard let self = self else { return [:] }
                return self.peerRegistry.snapshotByID
            },
            verifyPacketSignature: { [weak self] packet, signingPublicKey in
                self?.noiseService.verifyPacketSignature(packet, publicKey: signingPublicKey) ?? false
            },
            signedSenderDisplayName: { [weak self] packet, peerID in
                self?.signedSenderDisplayName(for: packet, from: peerID)
            },
            trackPacketSeen: { [weak self] packet in
                self?.gossipSyncManager?.onPublicPacketSeen(packet)
            },
            takeSelfBroadcastMessageID: { [weak self] packet in
                // Caller is on messageQueue, where the tracker is owned.
                self?.selfBroadcastTracker.takeMessageID(for: packet)
            },
            deliverPublicMessage: { [weak self] peerID, nickname, content, timestamp, messageID in
                // Single main-actor hop delivering `.publicMessageReceived`.
                self?.notifyUI { [weak self] in
                    self?.deliverTransportEvent(
                        .publicMessageReceived(
                            peerID: peerID,
                            nickname: nickname,
                            content: content,
                            timestamp: timestamp,
                            messageID: messageID
                        )
                    )
                }
            }
        )
    }

    /// Group broadcasts are opaque ciphertext to this layer: validate the
    /// outer envelope framing and freshness before admitting them into gossip
    /// backfill, relaying, or forwarding to the UI layer, where the group
    /// coordinator decrypts and authenticates against the roster.
    func handleGroupMessage(_ packet: BitchatPacket, from _: PeerID) -> Bool {
        let now = Date()
        let nowMs = UInt64(now.timeIntervalSince1970 * 1000)
        guard BLEPacketFreshnessPolicy.isBroadcastRecipient(packet.recipientID),
              !packet.payload.isEmpty,
              packet.timestamp <= nowMs &+ TransportConfig.bleMaxTimestampSkewMs,
              !BLEPacketFreshnessPolicy.isStale(
                  timestampMilliseconds: packet.timestamp,
                  now: now,
                  maxAgeSeconds: 6 * 3600
              ),
              let envelope = GroupMessageEnvelope.decode(packet.payload),
              envelope.ciphertext.count > 16 else { return false }

        gossipSyncManager?.onPublicPacketSeen(packet)

        let payload = packet.payload
        let timestamp = Date(timeIntervalSince1970: TimeInterval(packet.timestamp) / 1000)
        notifyUI { [weak self] in
            self?.deliverTransportEvent(.groupMessageReceived(payload: payload, timestamp: timestamp))
        }
        return true
    }

    /// Inbound public live-voice packet: broadcast-only, freshness-gated, and
    /// signature-verified against the claimed sender's announce (mirrors the
    /// public-message identity gate — `senderID` is attacker-controlled, so a
    /// valid packet signature is required before any audio reaches the UI).
    /// Returns whether the packet was accepted; rejected packets must not be
    /// relayed either, or spoofed 0x29 floods would still amplify.
    func handleVoiceFrame(_ packet: BitchatPacket, from peerID: PeerID) -> Bool {
        guard peerID != myPeerID else { return false }
        guard BLEPacketFreshnessPolicy.isBroadcastRecipient(packet.recipientID) else { return false }
        guard !BLEPacketFreshnessPolicy.isStale(
            timestampMilliseconds: packet.timestamp,
            now: Date(),
            maxAgeSeconds: TransportConfig.pttPublicFrameMaxAgeSeconds
        ) else { return false }

        let peersSnapshot = peerRegistry.snapshotByID
        let auth = verifyKnownPeerSignature(for: packet, peerID: peerID, peersSnapshot: peersSnapshot)
        guard auth.verifiedViaRegistry || auth.signedDisplayName != nil else {
            SecureLogger.warning("🚫 Dropping voice frame with missing/invalid signature for claimed sender \(peerID.id.prefix(8))…", category: .security)
            return false
        }
        guard let senderNickname = BLEPeerSenderDisplayName.resolveKnownPeer(
            peerID: peerID,
            localPeerID: myPeerID,
            localNickname: myNickname,
            peers: peersSnapshot,
            allowConnectedUnverified: false
        ) ?? auth.signedDisplayName else {
            return false
        }

        let payload = packet.payload
        let timestamp = Date(timeIntervalSince1970: TimeInterval(packet.timestamp) / 1000)
        notifyUI { [weak self] in
            self?.deliverTransportEvent(.publicVoiceFrameReceived(
                peerID: peerID,
                nickname: senderNickname,
                payload: payload,
                timestamp: timestamp
            ))
        }
        return true
    }

    @discardableResult
    func handleNoiseHandshake(_ packet: BitchatPacket, from peerID: PeerID) -> Bool {
        let result = noisePacketHandler.handleHandshakeWithResult(
            packet,
            from: peerID
        )
        // An inbound message 1 quarantines the old transport receive-only.
        // Keep its generation-bound BLE state intact: the manager's new
        // handshaking generation already gates every outbound policy, while
        // a rollback can become ready again without repeating capability
        // proof or announce side effects. Only the exact handshake candidate's
        // authenticated completion may promote the physical ingress link.
        if result.didEstablishAuthenticatedSession {
            markNoiseAuthenticatedIngressLink(for: packet, peerID: peerID)
            // The peer answered our handshake message, so a route that
            // carried it works. If this side started the handshake, it has
            // just written the last message: that one stays unanswered until
            // the peer sends something under the new session.
            sourceRouteFailures.stopAwaiting(.handshake, from: peerID.toShort())
        }
        return result.didEstablishAuthenticatedSession
    }

    @discardableResult
    func handleNoiseEncrypted(_ packet: BitchatPacket, from peerID: PeerID) -> Bool {
        let link = activePacketIngressLink
        let didDecrypt = noisePacketHandler.handleEncrypted(packet, from: peerID, ingressLink: link)
        if didDecrypt, let link {
            noteFreshMessage(on: link, from: peerID)
        }
        return didDecrypt
    }

    private func noteFreshMessage(on link: BLEIngressLinkID, from peerID: PeerID) {
        guard linkBindings.boundPeer(for: link) == peerID else { return }
        linkAuth.noteFreshMessage(on: link, from: peerID)
    }

    /// Builds the Noise packet handler environment. All queue hops and
    /// `noiseService` crypto calls stay here so `BLENoisePacketHandler`
    /// remains queue-agnostic and synchronously testable.
    func makeNoisePacketHandlerEnvironment() -> BLENoisePacketHandlerEnvironment {
        BLENoisePacketHandlerEnvironment(
            localPeerID: { [weak self] in
                self?.myPeerID ?? PeerID(str: "")
            },
            localPeerIDData: { [weak self] in
                self?.myPeerIDData ?? Data()
            },
            messageTTL: messageTTL,
            now: { Date() },
            processHandshakeMessage: { [weak self] peerID, message in
                guard let self else {
                    return NoiseHandshakeProcessingResult(
                        response: nil,
                        didEstablishAuthenticatedSession: false
                    )
                }
                return try self.noiseService.processHandshakeMessageWithResult(
                    from: peerID,
                    message: message,
                    ingress: self.noiseHandshakeIngress(claimedSender: peerID)
                )
            },
            hasNoiseSession: { [weak self] peerID in
                self?.noiseService.hasSession(with: peerID) ?? false
            },
            isAwaitingResponderHandshakeCompletion: { [weak self] peerID in
                self?.noiseService.isAwaitingResponderHandshakeCompletion(
                    with: peerID
                ) ?? false
            },
            initiateHandshake: { [weak self] peerID in
                // The handler only asks for this in reaction to a packet it
                // could not authenticate.
                guard let self else { return }
                self.initiateNoiseHandshake(
                    with: peerID,
                    inReactionTo: self.noiseHandshakeIngress(claimedSender: peerID)
                )
            },
            broadcastPacket: { [weak self] packet, completesHandshake in
                self?.broadcastPacket(packet, completesNoiseHandshake: completesHandshake)
            },
            updatePeerLastSeen: { [weak self] peerID in
                self?.updatePeerLastSeen(peerID)
            },
            decrypt: { [weak self] payload, peerID in
                guard let self = self else { throw NoiseEncryptionError.sessionNotEstablished }
                // Decrypt runs on the engine queue; the readiness callback
                // fires on the noise manager's queue; the session store is
                // a leaf lock, so the read is safe from there.
                let result = try self.noiseService.decryptWithSessionGeneration(
                    payload,
                    from: peerID,
                    establishedGenerationIsReady: { generation in
                        self.privateMediaSessions.currentGeneration(
                            for: peerID.toShort()
                        ) == generation
                    }
                )
                // The peer holds the session keys only once it has read the
                // last handshake message, so a route that carried that
                // message works.
                self.sourceRouteFailures.stopAwaiting(.sessionTraffic, from: peerID.toShort())
                return BLENoiseDecryptionResult(
                    plaintext: result.plaintext,
                    sessionGeneration: result.sessionGeneration
                )
            },
            clearSession: { [weak self] peerID in
                self?.clearNoiseSession(for: peerID)
            },
            handleAuthenticatedPeerState: { [weak self] peerID, payload, generation in
                self?.handleAuthenticatedPeerState(
                    payload,
                    from: peerID,
                    sessionGeneration: generation
                )
            },
            deliverNoisePayload: { [weak self] peerID, type, payload, timestamp in
                // A receipt read from the Noise session is the recipient's
                // own word that the named message arrived. Decryption runs
                // on the engine, which owns the route health cache.
                if type == .delivered || type == .readReceipt,
                   let messageID = String(data: payload, encoding: .utf8) {
                    self?.sourceRouteFailures.stopAwaiting(
                        .receipt(messageID: messageID),
                        from: peerID.toShort()
                    )
                }
                if type == .privateFile {
                    self?.fileTransferHandler.handlePrivatePayload(
                        payload,
                        from: peerID,
                        timestamp: timestamp
                    )
                    return
                }
                // Single main-actor hop delivering `.noisePayloadReceived`.
                self?.notifyUI { [weak self] in
                    self?.deliverTransportEvent(.noisePayloadReceived(
                        peerID: peerID,
                        type: type,
                        payload: payload,
                        timestamp: timestamp
                    ))
                }
            },
            didDecryptDeferredPacket: { [weak self] link, peerID in
                self?.noteFreshMessage(on: link, from: peerID)
            }
        )
    }

    /// Where the packet now being handled arrived, for charging the Noise
    /// handshake it starts. The link is the one the radio delivered the
    /// frame on; `claimedSender` only decides whether that link's own budget
    /// for its bound peer applies, or the one for everything else the link
    /// carries. Engine-confined.
    func noiseHandshakeIngress(claimedSender: PeerID) -> NoiseHandshakeIngress {
        guard let link = activePacketIngressLink else { return .unattributed }
        let linkKey: String
        switch link {
        case .central(let uuid):
            linkKey = "c:\(uuid)"
        case .peripheral(let uuid):
            linkKey = "p:\(uuid)"
        }
        return linkBindings.boundPeer(for: link) == claimedSender.toShort()
            ? .linkPeer(link: linkKey)
            : .relayed(link: linkKey)
    }

}
