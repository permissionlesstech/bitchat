import BitFoundation
import BitLogger
@preconcurrency import CoreBluetooth
import Foundation

extension BLEMeshEngine {
    // MARK: - Packet Broadcasting

    func broadcastPacket(
        _ packet: BitchatPacket,
        transferId: String? = nil,
        requiresPrivateMediaAdmission: Bool = false,
        precomputedMessageID: String? = nil,
        extraExcludedPeerID: PeerID? = nil,
        spoolEnqueuedAt: Date? = nil,
        isLocallyOriginated: Bool = true
    ) {
        guard !isPanicSuspended else {
            if requiresPrivateMediaAdmission, let transferId {
                privateMediaTransferAdmissions.finish(transferId)
            }
            return
        }
        if requiresPrivateMediaAdmission {
            guard let transferId,
                  privateMediaTransferAdmissions.isActive(transferId) else {
                if let transferId {
                    privateMediaTransferAdmissions.finish(transferId)
                }
                return
            }
        }
        // Re-clamp locally originated multi-hop packets to the current
        // effective TTL (e.g. if Stealth Mode was activated after queueing or
        // spooling). Relayed packets from other peers preserve their incoming
        // decremented TTL untouched, and presence/sync keep fixed protocol TTLs.
        var clampedPacket = packet
        if isLocallyOriginated,
           clampedPacket.type != MessageType.announce.rawValue,
           clampedPacket.type != MessageType.announceV2.rawValue,
           clampedPacket.type != MessageType.leave.rawValue,
           clampedPacket.type != MessageType.requestSync.rawValue {
            clampedPacket.ttl = min(clampedPacket.ttl, effectiveMessageTTL)
        }
        // Apply route if recipient exists (centralized route application)
        let packetToSend: BitchatPacket
        if let recipientPeerID = PeerID(hexData: clampedPacket.recipientID) {
            packetToSend = applyRouteIfAvailable(clampedPacket, to: recipientPeerID)
        } else {
            packetToSend = clampedPacket
        }
        let originatedFirstHop: PeerID? = (isLocallyOriginated && packetToSend.senderID == myPeerIDData)
            ? packetToSend.route?.first.flatMap(routingPeer(from:))
            : nil

        // Encode once using a small per-type padding policy, then delegate by type
        let padForBLE = BLEOutboundPacketPolicy.padsBLEFrame(for: packetToSend.type)

        // The 256-fragment ceiling exists to protect *current Android*
        // receivers, which only ever receive private media over the directed
        // raw-file migration fallback (they do not implement the encrypted
        // 0x20 path). Encrypted private media (`noiseEncrypted`) is sent only to
        // peers that advertised the `.privateMedia` capability — modern clients
        // that assemble up to the full receiver ceiling (see
        // `BLEFragmentAssemblyBuffer`'s 10,000-fragment guard) — so forcing them
        // down to Android's 256 cap would needlessly reject iOS→iOS photos in
        // the ~120–512 KiB range that work today. Restrict the low cap to the
        // migration fallback (directed `fileTransfer`); public media is
        // unaffected. Run the same planner the scheduler will use, after route
        // application, and reject before reserving a transfer slot or writing
        // any fragment.
        // TODO(#1434): negotiate an explicit per-peer fragment limit so a future
        // Android client that adopts the encrypted 0x20 path but still caps its
        // reassembler can advertise its own ceiling instead of relying on the
        // capability/type proxy above.
        if let transferId,
           PeerID(hexData: packetToSend.recipientID) != nil,
           packetToSend.type == MessageType.fileTransfer.rawValue {
            guard BLEOutboundFragmentPlanner.isPrivateMediaV1Compatible(
                packet: packetToSend,
                pad: padForBLE,
                maxChunk: nil,
                defaultChunkSize: defaultFragmentSize,
                bleMaxMTU: bleMaxMTU
            ) else {
                SecureLogger.warning(
                    "Private media rejected: exceeds cross-platform 256-fragment limit",
                    category: .security
                )
                TransferProgressManager.shared.rejectBeforeStart(
                    id: transferId,
                    reason: String(
                        localized: "content.delivery.reason.private_media_too_many_fragments",
                        defaultValue: "File is too large for this contact's client (more than 256 mesh fragments)",
                        comment: "Failure reason when private media exceeds the Android-compatible fragment limit"
                    )
                )
                if requiresPrivateMediaAdmission {
                    privateMediaTransferAdmissions.finish(transferId)
                }
                return
            }
        }

        // Route planning and fragment preflight can take enough time for a
        // user cancellation to win. Recheck before exposing even the test tap,
        // then check atomically with scheduler admission below.
        if requiresPrivateMediaAdmission {
            guard let transferId,
                  privateMediaTransferAdmissions.isActive(transferId) else {
                if let transferId {
                    privateMediaTransferAdmissions.finish(transferId)
                }
                return
            }
        }

        #if DEBUG
        _test_onOutboundPacket?(packetToSend)
        #endif

        // Band 3: forward compact eligible mesh packets (Group SOS/Crew,
        // Courier envelopes, compact messages/notices) to an attached LoRa
        // bridge without blocking BLE transmission.
        forwardPacketToLoRaBridgeIfEligible(packetToSend)

        if packetToSend.type == MessageType.fileTransfer.rawValue {
            sendFragmentedPacket(
                packetToSend,
                pad: padForBLE,
                maxChunk: nil,
                directedOnlyPeer: originatedFirstHop,
                transferId: transferId,
                requiresPrivateMediaAdmission: requiresPrivateMediaAdmission,
                isLocallyOriginated: isLocallyOriginated
            )
            return
        }
        // App-initiated private media is already one opaque Noise ciphertext.
        // Always fragment that outer packet so the existing transfer scheduler
        // retains progress/cancel behavior without exposing the file TLVs.
        if packetToSend.type == MessageType.noiseEncrypted.rawValue,
           let transferId,
           let recipientPeerID = PeerID(hexData: packetToSend.recipientID) {
            sendFragmentedPacket(
                packetToSend,
                pad: padForBLE,
                maxChunk: nil,
                directedOnlyPeer: originatedFirstHop ?? recipientPeerID,
                transferId: transferId,
                requiresPrivateMediaAdmission: requiresPrivateMediaAdmission,
                isLocallyOriginated: isLocallyOriginated
            )
            return
        }
        if requiresPrivateMediaAdmission {
            if let transferId {
                privateMediaTransferAdmissions.finish(transferId)
            }
            SecureLogger.error(
                "Private media admission reached an unsupported non-directed packet shape",
                category: .security
            )
            return
        }
        guard let data = packetToSend.toBinaryData(padding: padForBLE) else {
            SecureLogger.error("❌ Failed to convert packet to binary data", category: .ble)
            return
        }
        if packetToSend.type == MessageType.noiseEncrypted.rawValue {
            sendEncrypted(
                packetToSend,
                data: data,
                pad: padForBLE,
                originatedFirstHop: originatedFirstHop,
                precomputedMessageID: precomputedMessageID,
                extraExcludedPeerID: extraExcludedPeerID,
                spoolEnqueuedAt: spoolEnqueuedAt,
                isLocallyOriginated: isLocallyOriginated
            )
            return
        }
        sendOnAllLinks(
            packet: packetToSend,
            data: data,
            pad: padForBLE,
            directedOnlyPeer: originatedFirstHop,
            precomputedMessageID: precomputedMessageID,
            extraExcludedPeerID: extraExcludedPeerID,
            spoolEnqueuedAt: spoolEnqueuedAt,
            isLocallyOriginated: isLocallyOriginated
        )
    }

    private func sendEncrypted(
        _ packet: BitchatPacket,
        data: Data,
        pad: Bool,
        originatedFirstHop: PeerID? = nil,
        precomputedMessageID: String? = nil,
        extraExcludedPeerID: PeerID? = nil,
        spoolEnqueuedAt: Date? = nil,
        isLocallyOriginated: Bool = true
    ) {
        guard let recipientPeerID = PeerID(hexData: packet.recipientID) else { return }
        let linkTargetPeerID = originatedFirstHop ?? recipientPeerID
        var sentEncrypted = false

        let outboundPriority = BLEOutboundPacketPolicy.priority(for: packet, data: data)

        // Per-link limits for the specific peer (non-blocking lock-backed snapshot)
        let directLinks = snapshotDirectLinks(for: linkTargetPeerID)
        let directPeripheralState = directLinks.peripheralState
        let recipientCentral = directLinks.central

        // Only query peripheral MTU when the peripheral link is actually connected
        // and ready to write; an unconnected CBPeripheral reports CoreBluetooth's
        // default 20-byte fallback, which would spuriously fragment traffic bound
        // for a high-MTU dual-role central link below.
        if let state = directPeripheralState,
           state.isConnected,
           state.characteristic != nil {
            let peripheralMaxLen = state.peripheral.maximumWriteValueLength(for: .withoutResponse)
            if data.count > peripheralMaxLen {
                let chunk = BLEOutboundPacketPolicy.fragmentChunkSize(forLinkLimit: peripheralMaxLen)
                sendFragmentedPacket(
                    packet,
                    pad: pad,
                    maxChunk: chunk,
                    directedOnlyPeer: linkTargetPeerID,
                    isLocallyOriginated: isLocallyOriginated
                )
                return
            }
        }
        if let centralMaxLen = recipientCentral?.maximumUpdateValueLength,
           data.count > centralMaxLen {
            let chunk = BLEOutboundPacketPolicy.fragmentChunkSize(forLinkLimit: centralMaxLen)
            sendFragmentedPacket(
                packet,
                pad: pad,
                maxChunk: chunk,
                directedOnlyPeer: linkTargetPeerID,
                isLocallyOriginated: isLocallyOriginated
            )
            return
        }

        // Direct write via peripheral link
        if let state = directPeripheralState,
           state.isConnected,
           let characteristic = state.characteristic {
            emitEffect(.writePeripheral(
                data: data,
                peripheral: state.peripheral,
                characteristic: characteristic,
                priority: outboundPriority
            ))
            sentEncrypted = true
        }

        // Notify via central link (dual-role)
        if !sentEncrypted,
           let recipientCentral,
           let localCharacteristic = directLinks.characteristic {
            let accepted = notifyOrEnqueueIfAccepted(
                data: data,
                centrals: [recipientCentral],
                characteristic: localCharacteristic,
                context: "encrypted",
                requiredAuthenticatedPeer: nil
            )
            if accepted {
                sentEncrypted = true
            }
        }

        if !sentEncrypted {
            // Flood as last resort with recipient set; link aware
            sendOnAllLinks(
                packet: packet,
                data: data,
                pad: pad,
                directedOnlyPeer: linkTargetPeerID,
                precomputedMessageID: precomputedMessageID,
                extraExcludedPeerID: extraExcludedPeerID,
                spoolEnqueuedAt: spoolEnqueuedAt,
                isLocallyOriginated: isLocallyOriginated
            )
        }
    }

    /// The authenticated-link eligibility check runs here on the engine —
    /// the queue that owns bindings and rebinds — so fanout planning and
    /// the final check are serialized against identity changes by
    /// construction. Only the physical admission (updateValue and the
    /// backpressure queue) hops into `BLELinkLayer`.
    private func notifyOrEnqueueIfAccepted(
        data: Data,
        centrals: [CBCentral],
        characteristic: CBMutableCharacteristic,
        context: String,
        requiredAuthenticatedPeer: PeerID?
    ) -> Bool {
        let eligible: [CBCentral]
        if let peerID = requiredAuthenticatedPeer {
            eligible = centrals.filter { central in
                let link = BLEIngressLinkID.central(central.identifier.uuidString)
                return linkAuth.isAuthenticated(link, for: peerID)
                    && linkBindings.peer(forCentralUUID: central.identifier.uuidString) == peerID
            }
        } else {
            eligible = centrals
        }
        guard !eligible.isEmpty else { return false }

        return linkLayer.notifyOrEnqueueIfAccepted(
            data: data,
            centrals: eligible,
            characteristic: characteristic,
            context: context
        )
    }

    /// Returns true only when the packet was accepted by at least one current
    /// physical link (including its link-specific backpressure queue). A
    /// process-local directed spool is deliberately not success: callers
    /// that own a durable upstream copy must keep it retryable.
    @discardableResult
    private func sendOnAllLinks(
        packet: BitchatPacket,
        data: Data,
        pad: Bool,
        directedOnlyPeer: PeerID?,
        requireDirectPeerLink: Bool = false,
        requireNoiseAuthenticatedPeerLink: Bool = false,
        precomputedMessageID: String? = nil,
        extraExcludedPeerID: PeerID? = nil,
        spoolEnqueuedAt: Date? = nil,
        isLocallyOriginated: Bool = true
    ) -> Bool {
        guard !isPanicSuspended else { return false }

        let allLinks = snapshotAllLinks()
        let states = allLinks.peripheralStates
        // A link without a discovered characteristic cannot be written to
        // (the write loop below skips it); offering it to the planner only
        // wastes fanout slots — and a peer's single collapsed copy would be
        // silently dropped if its bound link is still mid-rediscovery.
        let connectedStates = states.filter { $0.isConnected && $0.characteristic != nil }
        let centralSnapshot = allLinks.centralSnapshot
        let localCharacteristic = allLinks.characteristic
        let subscribedCentrals = localCharacteristic == nil ? [] : centralSnapshot.centrals
        #if DEBUG
        let simulatedCentralLimits = _test_simulatedCentralNotifyLimits
        #else
        let simulatedCentralLimits: [String: Int] = [:]
        #endif

        // Fast path when no physical links are active: skip ingress SHA-256,
        // binding dictionaries, and fanout planning; delegate the spooling
        // decision to the planner so both paths share the exact same rule.
        if connectedStates.isEmpty && subscribedCentrals.isEmpty && simulatedCentralLimits.isEmpty {
            if !requireNoiseAuthenticatedPeerLink {
                let directedPeerHint = BLEOutboundLinkPlanner.directedPeerHint(for: packet, explicitPeer: directedOnlyPeer)
                let emptySelection = BLEFanoutSelection(peripheralIDs: [], centralIDs: [])
                if let only = directedPeerHint,
                   BLEOutboundLinkPlanner.shouldSpoolDirectedPacket(
                       directedPeerHint: directedPeerHint,
                       selectedLinks: emptySelection,
                       packetType: packet.type
                   ) {
                    spoolDirectedPacket(
                        packet,
                        recipientPeerID: only,
                        precomputedMessageID: precomputedMessageID,
                        enqueuedAt: spoolEnqueuedAt ?? Date(),
                        ingressPeerID: extraExcludedPeerID,
                        isLocallyOriginated: isLocallyOriginated
                    )
                }
            }
            return false
        }

        let resolvedMessageID: String?
        let ingressRecord: BLEIngressLinkRecord?
        let allIngressLinks: Set<BLEIngressLinkID>
        let allIngressPeers: Set<PeerID>
        if ingressLinks.isEmpty {
            resolvedMessageID = precomputedMessageID
            ingressRecord = nil
            allIngressLinks = []
            allIngressPeers = []
        } else {
            let messageID = precomputedMessageID ?? BLEIngressLinkRegistry.messageID(for: packet)
            resolvedMessageID = messageID
            ingressRecord = ingressLinks.record(forMessageID: messageID)
            allIngressLinks = ingressLinks.allLinks(forMessageID: messageID)
            allIngressPeers = ingressLinks.allPeerIDs(forMessageID: messageID)
        }
        var excludedPeerLinks = allIngressLinks
        for ingressPeer in allIngressPeers {
            excludedPeerLinks.formUnion(links(to: ingressPeer))
        }
        if let extraExcludedPeerID {
            excludedPeerLinks.formUnion(links(to: extraExcludedPeerID))
        }
        if requireNoiseAuthenticatedPeerLink {
            guard let directedOnlyPeer else { return false }
            let boundLinks = links(to: directedOnlyPeer)
            let authenticatedLinks = currentNoiseAuthenticatedLinks(to: directedOnlyPeer)
            guard !authenticatedLinks.isEmpty else { return false }
            excludedPeerLinks.formUnion(boundLinks.subtracting(authenticatedLinks))
        }
        let outboundPriority = BLEOutboundPacketPolicy.priority(for: packet, data: data)

        let connectedPeripheralIDs = connectedStates.map { $0.peripheral.identifier.uuidString }
        var centralIDs = subscribedCentrals.map { $0.identifier.uuidString }
        var centralNotifyLimits = subscribedCentrals.map { $0.maximumUpdateValueLength }
        if !simulatedCentralLimits.isEmpty {
            for (uuid, limit) in simulatedCentralLimits.sorted(by: { $0.key < $1.key })
            where !centralIDs.contains(uuid) {
                centralIDs.append(uuid)
                centralNotifyLimits.append(limit)
            }
        }
        let peripheralPeerBindings = Dictionary(uniqueKeysWithValues: connectedStates.compactMap { state -> (String, PeerID)? in
            let uuid = state.peripheral.identifier.uuidString
            return linkBindings.peer(forPeripheralID: uuid).map { (uuid, $0) }
        })
        let plan = BLEOutboundLinkPlanner.plan(
            packet: packet,
            dataCount: data.count,
            peripheralIDs: connectedPeripheralIDs,
            peripheralWriteLimits: connectedStates.map { $0.peripheral.maximumWriteValueLength(for: .withoutResponse) },
            centralIDs: centralIDs,
            centralNotifyLimits: centralNotifyLimits,
            ingressRecord: ingressRecord,
            excludedLinks: excludedPeerLinks,
            peripheralPeerBindings: peripheralPeerBindings,
            centralPeerBindings: centralSnapshot.peerIDsByCentralUUID,
            preferredPeripheralPerPeer: linkBindings.preferredPeripheralBindings,
            directAnnounceTTL: announceTTL,
            directedOnlyPeer: directedOnlyPeer,
            requireDirectPeerLink: requireDirectPeerLink || requireNoiseAuthenticatedPeerLink,
            precomputedMessageID: resolvedMessageID
        )

        if let chunk = plan.fragmentChunkSize {
            guard !plan.selectedLinks.peripheralIDs.isEmpty || !plan.selectedLinks.centralIDs.isEmpty else {
                return false
            }
            return sendFragmentedPacket(
                packet,
                pad: pad,
                maxChunk: chunk,
                directedOnlyPeer: directedOnlyPeer,
                requireDirectPeerLink: requireDirectPeerLink || requireNoiseAuthenticatedPeerLink,
                requireNoiseAuthenticatedPeerLink: requireNoiseAuthenticatedPeerLink,
                isLocallyOriginated: isLocallyOriginated
            )
        }

        // If directed and we currently have no links to forward on, spool for a short window
        if let only = plan.directedPeerHint,
           plan.shouldSpoolDirectedPacket {
            spoolDirectedPacket(
                packet,
                recipientPeerID: only,
                precomputedMessageID: resolvedMessageID,
                enqueuedAt: spoolEnqueuedAt ?? Date(),
                ingressPeerID: extraExcludedPeerID ?? ingressRecord?.peerID,
                isLocallyOriginated: isLocallyOriginated
            )
        }

        var acceptedByPhysicalLink = false

        // Writes to selected connected peripherals
        for s in connectedStates {
            let pid = s.peripheral.identifier.uuidString
            guard plan.selectedLinks.peripheralIDs.contains(pid) else { continue }
            if let ch = s.characteristic {
                if requireDirectPeerLink || requireNoiseAuthenticatedPeerLink {
                    acceptedByPhysicalLink = writeOrEnqueueIfAccepted(
                        data,
                        to: s.peripheral,
                        characteristic: ch,
                        priority: outboundPriority,
                        requiredAuthenticatedPeer: requireNoiseAuthenticatedPeerLink ? directedOnlyPeer : nil
                    ) || acceptedByPhysicalLink
                } else {
                    emitEffect(.writePeripheral(
                        data: data,
                        peripheral: s.peripheral,
                        characteristic: ch,
                        priority: outboundPriority
                    ))
                }
            }
        }
        // Notify selected subscribed centrals
        if let ch = localCharacteristic {
            let targets = subscribedCentrals.filter { plan.selectedLinks.centralIDs.contains($0.identifier.uuidString) }
            if !targets.isEmpty {
                if requireDirectPeerLink || requireNoiseAuthenticatedPeerLink {
                    acceptedByPhysicalLink = notifyOrEnqueueIfAccepted(
                        data: data,
                        centrals: targets,
                        characteristic: ch,
                        context: "directed",
                        requiredAuthenticatedPeer: requireNoiseAuthenticatedPeerLink ? directedOnlyPeer : nil
                    ) || acceptedByPhysicalLink
                } else {
                    let context = packet.type == MessageType.fragment.rawValue ? "fragment" : "broadcast"
                    emitEffect(.notifyCentrals(
                        data: data,
                        centrals: targets,
                        characteristic: ch,
                        context: context
                    ))
                }
            }
        }
        if requireDirectPeerLink || requireNoiseAuthenticatedPeerLink { return acceptedByPhysicalLink }
        return !plan.selectedLinks.peripheralIDs.isEmpty || !plan.selectedLinks.centralIDs.isEmpty
    }

    // Directed send helper (unicast to a specific peerID)
    @discardableResult
    func sendPacketDirected(
        _ packet: BitchatPacket,
        to peerID: PeerID,
        requireDirectPeerLink: Bool = false,
        requireNoiseAuthenticatedPeerLink: Bool = false,
        isLocallyOriginated: Bool = true
    ) -> Bool {
        var packetToSend = packet
        if isLocallyOriginated,
           packetToSend.type != MessageType.announce.rawValue,
           packetToSend.type != MessageType.announceV2.rawValue,
           packetToSend.type != MessageType.leave.rawValue,
           packetToSend.type != MessageType.requestSync.rawValue {
            packetToSend.ttl = min(packetToSend.ttl, effectiveMessageTTL)
        }
        #if DEBUG
        _test_onOutboundPacket?(packetToSend)
        #endif
        guard let data = packetToSend.toBinaryData(padding: false) else { return false }
        return sendOnAllLinks(
            packet: packetToSend,
            data: data,
            pad: false,
            directedOnlyPeer: peerID,
            requireDirectPeerLink: requireDirectPeerLink,
            requireNoiseAuthenticatedPeerLink: requireNoiseAuthenticatedPeerLink,
            isLocallyOriginated: isLocallyOriginated
        )
    }

    // MARK: - Directed store-and-forward
    private func spoolDirectedPacket(
        _ packet: BitchatPacket,
        recipientPeerID: PeerID,
        precomputedMessageID: String? = nil,
        enqueuedAt: Date = Date(),
        ingressPeerID: PeerID? = nil,
        isLocallyOriginated: Bool = false
    ) {
        let msgID = precomputedMessageID ?? BLEOutboundPacketPolicy.messageID(for: packet)
        onEngine {
            if self.pendingDirectedRelays.enqueue(
                packet: packet,
                recipient: recipientPeerID,
                messageID: msgID,
                enqueuedAt: enqueuedAt,
                ingressPeerID: ingressPeerID,
                isLocallyOriginated: isLocallyOriginated
            ) {
                SecureLogger.debug("🧳 Spooling directed packet for \(recipientPeerID) mid=\(msgID.prefix(8))…", category: .ble)
            }
        }
    }

    func flushDirectedSpool() {
        guard !isPanicSuspended else { return }
        // Runs from bleQueue maintenance: hop to the engine asynchronously
        // (bleQueue must never sync-wait on the engine). Move items out and
        // attempt broadcast; if still no links, they'll be re-spooled with
        // their original timestamp and ingress peer preserved.
        messageQueue.async { [weak self] in
            guard let self, !self.isPanicSuspended else { return }
            let toSend = self.pendingDirectedRelays.drainUnexpired(
                now: Date(),
                window: TransportConfig.bleDirectedSpoolWindowSeconds
            )
            let currentOriginateCap = self.effectiveMessageTTL
            for entry in toSend {
                var packet = entry.packet
                if entry.isLocallyOriginated {
                    packet.ttl = min(packet.ttl, currentOriginateCap)
                }
                self.broadcastPacket(
                    packet,
                    extraExcludedPeerID: entry.ingressPeerID,
                    spoolEnqueuedAt: entry.enqueuedAt,
                    isLocallyOriginated: entry.isLocallyOriginated
                )
            }
        }
    }
}
