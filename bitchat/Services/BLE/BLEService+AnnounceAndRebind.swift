import BitFoundation
import BitLogger
import CoreBluetooth
import Foundation

enum BLERedundantPeripheralDecision: Equatable {
    case none
    case repairPreferred(String)
    case retireOthers(keeping: String, repairPreferredIfCooldownActive: Bool)
}

extension BLEService {
    func handleAnnounce(_ packet: BitchatPacket, from peerID: PeerID) -> Bool {
        guard let result = announceHandler.handle(packet, from: peerID),
              result.isVerified else {
            return false
        }

        // Peers advertising PeerCapabilities (TLV 0x05) necessarily speak v2
        // BinaryProtocol (capabilities shipped after v2 framing). Recording v2
        // here lets source routing activate on verified announces without
        // switching announce packets to v2 (which v1-only clients would drop).
        if result.announcement.capabilities != nil {
            meshTopology.recordObservedVersion(2, for: result.peerID.routingData)
        }

        // A verified direct announce proves the sender owns the link it came
        // in on: bind an unbound link (deferred until after signature/trust
        // verification so unverified announces can never hijack a peer's
        // preferred link), heal any stale binding left by a peer-ID rotation,
        // and consolidate duplicate same-role connections onto that link.
        if result.isDirectAnnounce {
            let messageID = BLEIngressLinkRegistry.messageID(for: packet)
            verifiedDirectAnnounceOwners.set(messageID, value: result.peerID, now: Date())
            rebindLinkAfterVerifiedDirectAnnounce(packet, to: result.peerID)
            retireRedundantPeripheralLinks(packet, to: result.peerID)
        }

        // A capability bit in the public announce is only a discovery hint.
        // Start authentication promptly for a directly connected candidate,
        // but never pin private-media capability or trust prekey bundles until
        // encrypted 0x21 state arrives from the completed Noise session.
        let needsPrivateMediaProof = result.announcement.capabilities?.contains(.privateMedia) == true
            && privateMediaSendPolicy(to: result.peerID) == .awaitingCapabilityProof
        let needsPrekeySigningProof = result.announcement.capabilities?.contains(.prekeys) == true
            && identityManager.authenticatedSigningPublicKey(
                forFingerprint: result.announcement.noisePublicKey.sha256Fingerprint()
            ) == nil
        if result.isDirectAnnounce,
           (needsPrivateMediaProof || needsPrekeySigningProof),
           !noiseService.hasSession(with: result.peerID) {
            initiateNoiseHandshake(with: result.peerID)
        }

        // Retry any prekey bundle still pending for this owner. Bundles verify
        // only under the signing key that 0x21 binds, and
        // `handleAuthenticatedPeerState` also drains when that key arrives.
        drainPendingPrekeyBundles(for: result.peerID)

        // Bridge courier watch: a verified announce may add a peer whose
        // relay-parked drops we should start watching for.
        onVerifiedPeerAnnounce?(result.peerID)

        // Courier work: an announce is the moment we learn a peer's Noise
        // static key, so check whether we're carrying mail addressed to them
        // (or spray-able mail they could carry). Verified announces only.
        guard !courierStore.isEmpty else { return true }
        let noiseKey = result.announcement.noisePublicKey
        let authenticatedIngress = result.isDirectAnnounce
            && canDeliverSecurely(to: result.peerID)
            && isNoiseAuthenticatedIngressLink(for: packet, peerID: result.peerID)
        if authenticatedIngress {
            // The session was established on this still-bound ingress link.
            // A peer-level Noise session alone is not enough: it can outlive
            // its physical link while a replay rebinds an attacker's link to
            // the victim's ID.
            deliverCourierMail(to: result.peerID, noiseKey: noiseKey)
            sprayCourierMail(to: result.peerID, noiseKey: noiseKey, isVerifiedPeer: true)
        } else {
            // Relayed announce, or a direct-looking announce that has not yet
            // proved link ownership with Noise: push a speculative copy while
            // retaining the durable carried original.
            deliverCourierMailRemotely(to: result.peerID, noiseKey: noiseKey)
            if result.isDirectAnnounce,
               !hasCurrentNoiseAuthenticatedLink(to: result.peerID) {
                // A cached session may predate this physical link.
                // rebindLinkAfterVerifiedDirectAnnounce performs its atomic
                // ordinary reconnect after the binding is published.
                if !noiseService.hasSession(with: result.peerID) {
                    initiateNoiseHandshake(with: result.peerID)
                }
            }
        }
        return true
    }

    /// Returns whether `peerID` already owns a live Noise-authenticated link
    /// other than `link` (optionally restricted to peripheral links).
    /// Engine-confined.
    func hasOtherAuthenticatedLink(
        for peerID: PeerID,
        excluding link: BLEIngressLinkID,
        peripheralsOnly: Bool = false
    ) -> Bool {
        currentNoiseAuthenticatedLinks(to: peerID).contains { existingLink in
            guard existingLink != link else { return false }
            if case .central = existingLink {
                return !peripheralsOnly
            }
            return true
        }
    }

    /// Refuses rebinding an unauthenticated link away from `boundPeerID` when
    /// `boundPeerID` already owns another live Noise-authenticated link.
    /// Allows rotation when `link` itself is authenticated (avoiding deadlock
    /// on dual-authenticated links) or when no link is authenticated yet.
    /// Engine-confined.
    func isRebindRefusedByAuthenticatedPeerLink(
        link: BLEIngressLinkID,
        boundPeerID: PeerID,
        claimedSenderID: PeerID
    ) -> Bool {
        guard boundPeerID != claimedSenderID else { return false }
        guard !linkAuth.isAuthenticated(link, for: boundPeerID) else { return false }
        return hasOtherAuthenticatedLink(for: boundPeerID, excluding: link)
    }

    /// Returns whether `packet` is a direct rotation candidate arriving on a
    /// Noise-authenticated link for a different, currently unbound peer ID
    /// that has not already passed direct-announce verification in this window.
    /// Engine-confined.
    func isAuthenticatedLinkRotationAnnounce(
        _ packet: BitchatPacket,
        messageID: String,
        link: BLEIngressLinkID,
        claimedSenderID: PeerID
    ) -> Bool {
        guard let boundPeerID = linkBindings.boundPeer(for: link),
              boundPeerID != claimedSenderID,
              BLEIngressLinkRegistry.isDirectAnnounce(packet, directAnnounceTTL: messageTTL),
              linkAuth.isAuthenticated(link, for: boundPeerID),
              verifiedDirectAnnounceOwners.value(for: messageID, now: Date()) != claimedSenderID else {
            return false
        }
        return linkBindings.links(to: claimedSenderID).isEmpty
    }

    /// Binds a previously unbound link only after the direct announce it
    /// carried passed full signature and trust-policy verification. Refuses to
    /// overwrite `preferredPeripheral` when `peerID` already owns a different
    /// Noise-authenticated peripheral link. Engine-confined.
    func bindUnboundLinkAfterVerifiedDirectAnnounce(_ link: BLEIngressLinkID, to peerID: PeerID) {
        switch link {
        case .peripheral(let peripheralUUID):
            guard !hasOtherAuthenticatedLink(for: peerID, excluding: link, peripheralsOnly: true) else {
                SecureLogger.warning(
                    "🚫 Refusing unbound peripheral bind to \(peerID.id.prefix(8))…: peer already owns a Noise-authenticated peripheral link",
                    category: .security
                )
                return
            }
            bindPeripheralLink(peripheralUUID, to: peerID)
            SecureLogger.info(
                "🔗 Link bound link=p:\(peripheralUUID.prefix(8))… peer=\(peerID.id.prefix(8))…",
                category: .ble
            )
        case .central(let centralUUID):
            linkBindings.bindCentral(centralUUID, to: peerID)
            SecureLogger.info(
                "🔗 Link bound link=c:\(centralUUID.prefix(8))… peer=\(peerID.id.prefix(8))…",
                category: .ble
            )
        }
        refreshLocalTopology()
    }

    /// When a peer relaunches it rotates its ephemeral peer ID, but an
    /// already-open BLE connection keeps its old peripheral/central→peerID
    /// binding. Until that binding heals, the rotated peer shows up twice in
    /// the peer list and its directed traffic on this link is dropped as
    /// spoofed. A signature-verified direct announce proves the claimed
    /// sender owns the link it arrived on, so rebind the link to the new ID
    /// and retire the old identity.
    /// Engine-confined: the whole rebind — containment checks, proof
    /// retirement, binding flip, reconnect decision, and rotated-identity
    /// retirement — is one engine slot, so no observer can see a
    /// half-applied rotation. Only the physical connection cancels hop to
    /// bleQueue.
    func rebindLinkAfterVerifiedDirectAnnounce(_ packet: BitchatPacket, to peerID: PeerID) {
        guard let link = activePacketIngressLink ?? ingressLinks.link(for: packet) else { return }
        let linkUUID: String
        let previousPeerID: PeerID?
        switch link {
        case .peripheral(let peripheralUUID):
            linkUUID = peripheralUUID
            previousPeerID = linkBindings.peer(forPeripheralID: peripheralUUID)
        case .central(let centralUUID):
            linkUUID = centralUUID
            previousPeerID = linkBindings.peer(forCentralUUID: centralUUID)
        }
        guard let previousPeerID else {
            bindUnboundLinkAfterVerifiedDirectAnnounce(link, to: peerID)
            refreshNoiseSessionForVerifiedDirectLink(
                link: link,
                peerID: peerID
            )
            return
        }
        guard previousPeerID != peerID else {
            refreshNoiseSessionForVerifiedDirectLink(
                link: link,
                peerID: peerID
            )
            return
        }

        // The signature does not authenticate directness (TTL is excluded
        // from signing because relays mutate it), so a "verified direct"
        // announce can be a replay of another peer's fresh announce with
        // its TTL restored. Contain what a forged rebind could do:
        // never steal an identity another live link already owns, and
        // allow at most one rebind per link per cooldown window so two
        // identities can't fight over a link in a replay flip-flop.
        guard !isRebindRefusedByAuthenticatedPeerLink(
            link: link,
            boundPeerID: previousPeerID,
            claimedSenderID: peerID
        ) else {
            SecureLogger.warning(
                "🚫 Refusing link rebind from \(previousPeerID.id.prefix(8))… to \(peerID.id.prefix(8))…: previous peer owns another Noise-authenticated link",
                category: .security
            )
            return
        }
        guard linkBindings.links(to: peerID).isEmpty else {
            SecureLogger.warning("🚫 Refusing link rebind to \(peerID.id.prefix(8))…: identity already owns another live link", category: .security)
            return
        }
        let now = Date()
        guard linkAuth.permitRebind(
            linkUUID: linkUUID,
            now: now,
            cooldown: TransportConfig.bleLinkRebindCooldownSeconds
        ) else {
            SecureLogger.warning("🚫 Refusing link rebind to \(peerID.id.prefix(8))…: rebind cooldown active for this link", category: .security)
            return
        }

        // A Noise proof belongs to the old physical binding. Never carry
        // it across an announce-driven rebind, whose direct TTL is
        // replayable; the new owner must complete a fresh handshake.
        linkAuth.retireLink(link)
        switch link {
        case .peripheral(let peripheralUUID):
            bindPeripheralLink(peripheralUUID, to: peerID)
        case .central(let centralUUID):
            linkBindings.bindCentral(centralUUID, to: peerID)
        }
        // Same engine slot as the rebind: no observer may see the new
        // binding while a cached peer-level sender is still considered
        // established.
        refreshNoiseSessionForVerifiedDirectLink(
            link: link,
            peerID: peerID
        )
        SecureLogger.info(
            "🔄 Link rebound link=\(linkUUID.prefix(8))… peer=\(previousPeerID.id.prefix(8))… → \(peerID.id.prefix(8))…",
            category: .ble
        )
        refreshLocalTopology()
        // The announce that triggered this rebind was upserted as
        // disconnected: the registry ran while the link still belonged
        // to the previous ID (the ambiguous state BLEAnnounceHandler
        // denies the connected shortcut). The rebind has now
        // containment-checked the claim and the identity owns a live
        // link, so promote it — otherwise a healed rotation leaves a
        // live link that reads as disconnected until the next announce.
        promoteReboundPeerToConnected(peerID)
        // Any other peripheral links still bound to the rotated-away ID
        // are stale duplicates of the same physical device (its restored
        // connections outlived the relaunch that rotated the ID): cancel
        // them now instead of leaving ghost links that spray duplicate
        // traffic until the inactivity timeout.
        cancelBoundPeripheralLinks(to: previousPeerID, keeping: linkUUID)
        // Links we cannot cancel (the remote owns its central connections)
        // must still stop claiming the dead identity, or it lingers as a
        // ghost peer that the NEW identity's own traffic keeps refreshing
        // (issue #1538).
        releaseLinksBoundToRotatedPeer(previousPeerID)
        retireRotatedPeer(previousPeerID)
    }

    /// Unbinds every link still bound to an identity a verified direct
    /// announce just rotated away from, and retires those links' Noise
    /// proofs.
    ///
    /// Release, deliberately not rebind: a rotation announce proves only
    /// that *its own* link's device now presents as the new ID, so binding
    /// a different link to that ID on this evidence is exactly what the
    /// #1401 containment rule ("never steal an identity another live link
    /// already owns") forbids — and that rule stays intact. Unbinding is
    /// strictly less trusting than any binding, and it is correct under
    /// both readings of a second link bound to the retired ID: either it is
    /// the same physical device (dual links to one phone, the field case),
    /// or one of the two links is a spoofer holding a forged binding —
    /// since a peer ID is derived from a Noise key fingerprint, two devices
    /// cannot both legitimately own it. Dropping the binding is right in
    /// the first case and a win in the second.
    ///
    /// Released links then converge through the ordinary unbound-link path:
    /// the next verified direct announce on the link binds it to whoever it
    /// actually carries. Until then the link's frames attribute to their
    /// claimed sender rather than to a dead ID.
    ///
    /// Residual (unchanged in kind from what the containment already
    /// accepts): an attacker who has bound their own link to X — possible
    /// by replaying X's raw announce onto an unbound link — can drive a
    /// rebind on it and so evict X's registry entry. X's next announce
    /// re-binds its real links and restores presence, and the per-link
    /// rebind cooldown bounds the repetition rate.
    func releaseLinksBoundToRotatedPeer(_ peerID: PeerID) {
        for link in linkBindings.links(to: peerID) {
            linkAuth.retireLink(link)
            switch link {
            case .peripheral(let peripheralUUID):
                // No survivor: every link this peer holds is being released.
                _ = linkBindings.peripheralRemoved(peripheralUUID) { _ in nil }
            case .central(let centralUUID):
                _ = linkBindings.centralRemoved(centralUUID)
            }
        }
    }

    /// Chooses whether redundant-link consolidation should do nothing, repair
    /// `preferredPeripheral` onto a live Noise-authenticated peripheral link
    /// without cancelling duplicates or consuming retirement cooldown, or run
    /// normal consolidation.
    static func redundantPeripheralDecision(
        ingressPeripheralUUID: String?,
        preferredPeripheralUUID: String?,
        links: [BLERedundantLinkPolicy.PeripheralLink],
        authenticatedPeripheralUUIDs: Set<String>,
        peerID: PeerID
    ) -> BLERedundantPeripheralDecision {
        let authenticatedConnected = links.filter {
            $0.peerID == peerID && $0.isConnected && authenticatedPeripheralUUIDs.contains($0.uuid)
        }
        let keptUUID = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: ingressPeripheralUUID,
            mostRecentlyBoundUUID: preferredPeripheralUUID,
            links: links,
            peerID: peerID
        )

        guard !authenticatedConnected.isEmpty else {
            return keptUUID.map {
                .retireOthers(keeping: $0, repairPreferredIfCooldownActive: false)
            } ?? .none
        }

        let writable = authenticatedConnected.filter(\.hasCharacteristic)
        let candidates = writable.isEmpty ? authenticatedConnected : writable
        let preferredIsUsableAuthenticated = preferredPeripheralUUID.map { preferred in
            candidates.contains(where: { $0.uuid == preferred })
        } ?? false
        if let keptUUID, authenticatedPeripheralUUIDs.contains(keptUUID) {
            return .retireOthers(
                keeping: keptUUID,
                repairPreferredIfCooldownActive: !preferredIsUsableAuthenticated
            )
        }
        if preferredIsUsableAuthenticated {
            return .none
        }

        let chosen: String?
        if let newestDate = candidates.compactMap(\.lastConnectedAt).max() {
            chosen = candidates.filter { $0.lastConnectedAt == newestDate }.map(\.uuid).min()
        } else {
            chosen = candidates.map(\.uuid).min()
        }
        return chosen.map(BLERedundantPeripheralDecision.repairPreferred) ?? .none
    }

    /// After a restore relaunch the same phone can reappear under a fresh
    /// peripheral UUID while its restored connection lives on, leaving
    /// several live central-role connections to one peer that each carry
    /// every packet (field-verified: every voice frame arrived 2-3x). A
    /// verified direct announce is the consolidation point: keep the link it
    /// proves live (or the peer's most recently bound one) and cancel the
    /// rest. Only same-role duplicates are touched — one connection per role
    /// is the normal dual-role topology — and only connections we own as
    /// central: the peer's central subscriptions on our peripheral manager
    /// are its connections to cancel, and it runs this same policy.
    ///
    /// Directness is forgeable (TTL is unsigned), so a replayed announce
    /// could nominate the replayer's link as the survivor. Containment
    /// mirrors the rotation rebind: only links already BOUND to the peer are
    /// retired (announce-evidenced, never pre-announce links), at most one
    /// retirement per peer per cooldown window, and the peer keeps a live
    /// link either way.
    func retireRedundantPeripheralLinks(_ packet: BitchatPacket, to peerID: PeerID) {
        let ingressLink = activePacketIngressLink ?? ingressLinks.link(for: packet)
        var ingressPeripheralUUID: String?
        if case .peripheral(let uuid) = ingressLink {
            ingressPeripheralUUID = uuid
        }
        let links = peripheralLinkPolicySnapshot()
        let authenticatedPeripheralUUIDs = Set(currentNoiseAuthenticatedLinks(to: peerID).compactMap { link -> String? in
            guard case .peripheral(let uuid) = link else { return nil }
            return uuid
        })

        switch Self.redundantPeripheralDecision(
            ingressPeripheralUUID: ingressPeripheralUUID,
            preferredPeripheralUUID: linkBindings.preferredPeripheralUUID(for: peerID),
            links: links,
            authenticatedPeripheralUUIDs: authenticatedPeripheralUUIDs,
            peerID: peerID
        ) {
        case .none:
            return
        case .repairPreferred(let authUUID):
            bindPeripheralLink(authUUID, to: peerID)
            refreshLocalTopology()
        case .retireOthers(let keptUUID, let repairPreferredIfCooldownActive):
            guard linkAuth.permitRedundantRetirement(
                peerID: peerID,
                now: Date(),
                cooldown: TransportConfig.bleLinkRebindCooldownSeconds
            ) else {
                if repairPreferredIfCooldownActive {
                    bindPeripheralLink(keptUUID, to: peerID)
                    refreshLocalTopology()
                }
                return
            }
            // The survivor becomes the peer's reverse-mapped link so directed
            // sends follow the consolidation.
            bindPeripheralLink(keptUUID, to: peerID)
            cancelBoundPeripheralLinks(to: peerID, keeping: keptUUID)
            refreshLocalTopology()
        }
    }

    /// Cancels our central-role connections whose link is bound to `peerID`,
    /// except `keptUUID`. Engine-confined: each binding is retired BEFORE
    /// the cancel is issued, so didDisconnectPeripheral's identity hop sees
    /// no peer binding and skips its peer-disconnect bookkeeping — the peer
    /// is still live (on the kept link, or under its rotated identity).
    /// Only the physical discard and the CoreBluetooth cancel hop to
    /// bleQueue.
    func cancelBoundPeripheralLinks(to peerID: PeerID, keeping keptUUID: String?) {
        let retiring = BLERedundantLinkPolicy.peripheralUUIDsToRetire(
            links: peripheralLinkPolicySnapshot(),
            peerID: peerID,
            keeping: keptUUID ?? ""
        )
        for uuid in retiring {
            retirePeripheralLinkIdentity(uuid)
            SecureLogger.info(
                "🔗 Retiring redundant link \(uuid.prefix(8))… bound to \(peerID.id.prefix(8))…\(keptUUID.map { " (keeping \($0.prefix(8))…)" } ?? "")",
                category: .ble
            )
            bleQueue.async { [weak self] in
                guard let self,
                      let state = self.linkStateStore.state(forPeripheralID: uuid) else { return }
                self.radio.recordRedundantLinkRetirement(peripheralID: uuid)
                self.discardPeripheralLinkPhysical(uuid)
                self.centralManager?.cancelPeripheralConnection(state.peripheral)
            }
        }
    }

    /// Engine-confined: physical link rows joined with their engine-owned
    /// bindings.
    func peripheralLinkPolicySnapshot() -> [BLERedundantLinkPolicy.PeripheralLink] {
        let physical = readLinkState { store in
            store.peripheralStates.map {
                (uuid: $0.peripheral.identifier.uuidString,
                 isConnected: $0.isConnected,
                 hasCharacteristic: $0.characteristic != nil,
                 lastConnectedAt: $0.lastConnectedAt)
            }
        }
        return physical.map {
            BLERedundantLinkPolicy.PeripheralLink(
                uuid: $0.uuid,
                peerID: linkBindings.peer(forPeripheralID: $0.uuid),
                isConnected: $0.isConnected,
                hasCharacteristic: $0.hasCharacteristic,
                lastConnectedAt: $0.lastConnectedAt
            )
        }
    }

    /// After a successful verified rebind the new identity owns a live link,
    /// but its announce was stored disconnected (the link was still bound to
    /// the rotated-away ID when the registry upsert ran). Flip it to
    /// connected and republish so routing and the peer list see the healed
    /// link. The `.peerConnected` UI event already fired from the announce
    /// path (new/reconnected + direct), so only list state needs refreshing.
    func promoteReboundPeerToConnected(_ peerID: PeerID) {
        let promoted = peerRegistry.mutate { $0.markConnected(peerID) }
        guard promoted else { return }
        refreshLocalTopology()
        publishFullPeerData()
        notifyUI { [weak self] in
            guard let self else { return }
            let currentPeerIDs = self.peerRegistry.peerIDs
            self.deliverTransportEvent(.peerListUpdated(currentPeerIDs))
        }
    }

    /// Rotation is an implicit leave of the old identity: drop it immediately
    /// instead of letting a ghost duplicate linger for the reachability
    /// retention window.
    func retireRotatedPeer(_ peerID: PeerID) {
        let removed = peerRegistry.mutate { $0.remove(peerID) != nil }
        guard removed else { return }
        gossipSyncManager?.removeAnnouncementForPeer(peerID)
        refreshLocalTopology()
        notifyUI { [weak self] in
            guard let self else { return }
            let currentPeerIDs = self.peerRegistry.peerIDs
            self.deliverTransportEvent(.peerDisconnected(peerID))
            self.deliverTransportEvent(.peerListUpdated(currentPeerIDs))
        }
    }

    /// Builds the announce handler environment. All queue hops stay here so
    /// `BLEAnnounceHandler` remains queue-agnostic and synchronously testable.
    func makeAnnounceHandlerEnvironment() -> BLEAnnounceHandlerEnvironment {
        BLEAnnounceHandlerEnvironment(
            localPeerID: { [weak self] in
                self?.myPeerID ?? PeerID(str: "")
            },
            messageTTL: messageTTL,
            now: { Date() },
            existingPeerKeys: { [weak self] peerID in
                guard let self = self else { return (nil, nil) }
                return onEngine {
                    let info = self.peerRegistry.info(for: peerID)
                    return (info?.noisePublicKey, info?.signingPublicKey)
                }
            },
            persistedSigningPublicKey: { [weak self] peerID in
                // Same synchronous identity-manager read pattern as
                // signedSenderDisplayName(for:from:); the manager serializes
                // access on its own internal queue.
                guard let self = self else { return nil }
                return self.identityManager.getCryptoIdentitiesByPeerIDPrefix(peerID)
                    .compactMap { $0.signingPublicKey }
                    .first
            },
            authenticatedSigningPublicKey: { [weak self] noisePublicKey in
                self?.identityManager.authenticatedSigningPublicKey(
                    forFingerprint: noisePublicKey.sha256Fingerprint()
                )
            },
            verifySignature: { [weak self] packet, signingPublicKey in
                self?.noiseService.verifyPacketSignature(packet, publicKey: signingPublicKey) ?? false
            },
            linkState: { [weak self] peerID in
                self?.directLinkState(for: peerID) ?? .none
            },
            linkBoundToOtherPeer: { [weak self] packet, peerID in
                // Reads the CURRENT binding — i.e. the state before
                // rebindLinkAfterVerifiedDirectAnnounce (which runs after the
                // handler) may steal the link and promote the new owner to
                // connected. See the caller in BLEAnnounceHandler for why the
                // residual forged-presence window this leaves is accepted.
                guard let self else { return false }
                guard let link = self.activePacketIngressLink ?? self.ingressLinks.link(for: packet) else { return false }
                guard let boundPeerID = self.linkBindings.boundPeer(for: link) else { return false }
                return boundPeerID != peerID
            },
            withRegistryBarrier: { [weak self] body in
                self?.onEngine { body() }
            },
            upsertVerifiedAnnounce: { [weak self] peerID, announcement, isConnected, now in
                // Called from inside withRegistryBarrier; access registry directly.
                guard let self = self else {
                    return BLEPeerAnnounceUpdate(isNewPeer: false, wasDisconnected: false, previousNickname: nil)
                }
                return self.peerRegistry.mutate {
                    $0.upsertVerifiedAnnounce(
                        peerID: peerID,
                        nickname: announcement.nickname,
                        noisePublicKey: announcement.noisePublicKey,
                        signingPublicKey: announcement.signingPublicKey,
                        isConnected: isConnected,
                        // Propagate `nil` (registry refused the announce because it
                        // carries a signing key different from the pinned one) so
                        // the handler's guard rejects it instead of overwriting the
                        // pinned identity. Main's capabilities/bridgeGeohash are
                        // preserved.
                        now: now,
                        capabilities: announcement.capabilities,
                        bridgeGeohash: announcement.bridgeGeohash
                    )
                }
            },
            shouldEmitReconnectLog: { [weak self] peerID, now in
                // Called from inside withRegistryBarrier; access debouncer directly.
                self?.reconnectLogDebouncer.shouldEmit(
                    peerID: peerID,
                    now: now,
                    minimumInterval: TransportConfig.bleReconnectLogDebounceSeconds
                ) ?? false
            },
            updateTopology: { [weak self] peerID, neighbors in
                self?.meshTopology.updateNeighbors(for: peerID.routingData, neighbors: neighbors)
            },
            persistIdentity: { [weak self] announcement in
                self?.identityManager.upsertCryptographicIdentity(
                    fingerprint: announcement.noisePublicKey.sha256Fingerprint(),
                    noisePublicKey: announcement.noisePublicKey,
                    signingPublicKey: announcement.signingPublicKey,
                    claimedNickname: announcement.nickname
                )
            },
            dedupContains: { [weak self] id in
                self?.messageDeduplicator.contains(id) ?? true
            },
            dedupMarkProcessed: { [weak self] id in
                self?.messageDeduplicator.markProcessed(id)
            },
            deliverAnnounceUIEvents: { [weak self] peerID, notifyPeerConnected, scheduleInitialSync in
                guard let self else { return }
                if notifyPeerConnected || scheduleInitialSync {
                    // Single main-actor hop so event order is guaranteed:
                    // .peerConnected → initial sync scheduling → .peerListUpdated.
                    self.notifyUI { [weak self] in
                        guard let self = self else { return }
                        if notifyPeerConnected {
                            self.deliverTransportEvent(.peerConnected(peerID))
                        }
                        if scheduleInitialSync {
                            self.gossipSyncManager?.scheduleInitialSyncToPeer(peerID, delaySeconds: 1.0)
                        }
                        let currentPeerIDs = self.peerRegistry.peerIDs
                        self.requestPeerDataPublish()
                        self.deliverTransportEvent(.peerListUpdated(currentPeerIDs))
                    }
                } else {
                    // Coalesce multi-hop/attribute updates on the 100ms publish window
                    // instead of fanning out an O(P²) MainActor sweep per announce.
                    self.requestPeerDataPublish(includePeerListEvent: true)
                }
            },
            trackPacketSeen: { [weak self] packet in
                self?.gossipSyncManager?.onPublicPacketSeen(packet)
            },
            sendAnnounceBack: { [weak self] in
                self?.sendAnnounce(forceSend: true)
            },
            scheduleAfterglow: { [weak self] delay in
                self?.engineScheduler.schedule(after: delay) { [weak self] in
                    self?.sendAnnounce(forceSend: true)
                }
            }
        )
    }

}
