import BitFoundation
import BitLogger
@preconcurrency import CoreBluetooth
import Foundation

extension BLEService {
    // MARK: - Packet Broadcasting

    func broadcastPacket(
        _ packet: BitchatPacket,
        transferId: String? = nil,
        requiresPrivateMediaAdmission: Bool = false,
        precomputedMessageID: String? = nil,
        extraExcludedPeerID: PeerID? = nil,
        spoolEnqueuedAt: Date? = nil
    ) {
        // Presence has no routable sender identity. The only permitted egress
        // is a single immediate write to an authenticated physical link.
        guard packet.type != MessageType.announceV2.rawValue else { return }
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
        // Apply route if recipient exists (centralized route application)
        let packetToSend: BitchatPacket
        if let recipientPeerID = PeerID(hexData: packet.recipientID) {
            packetToSend = applyRouteIfAvailable(packet, to: recipientPeerID)
        } else {
            packetToSend = packet
        }
        let originatedFirstHop: PeerID? = (packetToSend.senderID == myPeerIDData)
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
                requiresPrivateMediaAdmission: requiresPrivateMediaAdmission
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
                requiresPrivateMediaAdmission: requiresPrivateMediaAdmission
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
                spoolEnqueuedAt: spoolEnqueuedAt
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
            spoolEnqueuedAt: spoolEnqueuedAt
        )
    }

    private func sendEncrypted(
        _ packet: BitchatPacket,
        data: Data,
        pad: Bool,
        originatedFirstHop: PeerID? = nil,
        precomputedMessageID: String? = nil,
        extraExcludedPeerID: PeerID? = nil,
        spoolEnqueuedAt: Date? = nil
    ) {
        guard let recipientPeerID = PeerID(hexData: packet.recipientID) else { return }
        let linkTargetPeerID = originatedFirstHop ?? recipientPeerID
        var sentEncrypted = false

        let outboundPriority = BLEOutboundPacketPolicy.priority(for: packet, data: data)

        // Per-link limits for the specific peer (single bleQueue.sync hop)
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
                sendFragmentedPacket(packet, pad: pad, maxChunk: chunk, directedOnlyPeer: linkTargetPeerID)
                return
            }
        }
        if let centralMaxLen = recipientCentral?.maximumUpdateValueLength,
           data.count > centralMaxLen {
            let chunk = BLEOutboundPacketPolicy.fragmentChunkSize(forLinkLimit: centralMaxLen)
            sendFragmentedPacket(packet, pad: pad, maxChunk: chunk, directedOnlyPeer: linkTargetPeerID)
            return
        }

        // Direct write via peripheral link
        if let state = directPeripheralState,
           state.isConnected,
           let characteristic = state.characteristic {
            writeOrEnqueue(data, to: state.peripheral, characteristic: characteristic, priority: outboundPriority)
            sentEncrypted = true
        }

        // Notify via central link (dual-role)
        if !sentEncrypted,
           let recipientCentral,
           let localCharacteristic = readLinkState({ _ in self.characteristic }) {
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
                spoolEnqueuedAt: spoolEnqueuedAt
            )
        }
    }

    private func enqueuePendingNotification(data: Data, centrals: [CBCentral]?, context: String) {
        guard !isPanicSuspended else { return }
        bleQueue.async { [weak self] in
            guard let self = self else { return }
            guard !self.isPanicSuspended else { return }
            let result = self.pendingNotifications.enqueue(
                data: data,
                targets: centrals,
                capCount: TransportConfig.blePendingNotificationsCapCount
            )

            if case let .enqueued(count) = result {
                self.logBackpressureSampled("📋 Queued \(context) packet for retry (pending=\(count))")
                return
            }

            // Primary ring is full: stage into the bounded readiness-driven FIFO
            // overflow backlog (drained by `peripheralManagerIsReady`) instead of
            // spawning an independent 80-attempt polling timer per packet.
            let maxAttempts = max(1, TransportConfig.bleNotificationRetryMaxAttempts)
            let retryWindowSeconds = Double(
                TransportConfig.bleNotificationRetryDelayMs * maxAttempts * (maxAttempts + 1) / 2
            ) / 1_000.0
            let now = Date()
            let admitted = self.pendingNotifications.enqueueOverflow(
                data: data,
                targets: centrals,
                expiresAt: now.addingTimeInterval(retryWindowSeconds),
                maxOverflowCount: max(TransportConfig.blePendingNotificationsCapCount * 8, 1024),
                now: now
            )
            if admitted {
                self.logBackpressureSampled(
                    "📋 Staged \(context) packet into overflow backlog (pending=\(self.pendingNotifications.count), overflow=\(self.pendingNotifications.overflowCount))"
                )
            } else {
                SecureLogger.error(
                    "❌ Dropping \(context) packet: notification overflow backlog full (pending=\(self.pendingNotifications.count), overflow=\(self.pendingNotifications.overflowCount))",
                    category: .ble
                )
            }
        }
    }

    /// Synchronously admits a notification to the link-specific retry queue.
    /// Destructive courier handoff uses this result as its commit point, so a
    /// full process-local queue must be reported as rejection, not success.
    private func enqueuePendingNotificationIfAccepted(
        data: Data,
        centrals: [CBCentral],
        context: String
    ) -> Bool {
        dispatchPrecondition(condition: .onQueue(bleQueue))
        let result = pendingNotifications.enqueue(
            data: data,
            targets: centrals,
            capCount: TransportConfig.blePendingNotificationsCapCount
        )
        switch result {
        case let .enqueued(count):
            SecureLogger.debug("📋 Queued \(context) packet for retry (pending=\(count))", category: .ble)
            return true
        case let .full(count):
            SecureLogger.warning("⚠️ Rejecting \(context) packet: notification queue full (pending=\(count))", category: .ble)
            return false
        }
    }

    /// The authenticated-link eligibility check runs here on the engine —
    /// the queue that owns bindings and rebinds — so fanout planning and
    /// the final check are serialized against identity changes by
    /// construction. Only the physical admission (updateValue and the
    /// backpressure queue) hops to `bleQueue`; a central that physically
    /// departs in between is a harmless no-op delivery.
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

        let accept = { [self] in
            if peripheralManager?.updateValue(data, for: characteristic, onSubscribedCentrals: eligible) == true {
                return true
            }
            return enqueuePendingNotificationIfAccepted(
                data: data,
                centrals: eligible,
                context: context
            )
        }
        // queue-contract-ok: engine → bleQueue is the sanctioned sync direction.
        return bleQueue.sync(execute: accept)
    }

    private func notifyOrEnqueueOnBLEQueue(
        data: Data,
        centrals: [CBCentral],
        characteristic: CBMutableCharacteristic,
        context: String
    ) {
        guard !isPanicSuspended else { return }
        bleQueue.async { [weak self] in
            guard let self = self, !self.isPanicSuspended else { return }
            let success = self.peripheralManager?.updateValue(
                data,
                for: characteristic,
                onSubscribedCentrals: centrals
            ) ?? false
            if !success {
                // Notification queue full - queue for retry to prevent silent packet loss
                // This is critical for fragment delivery reliability
                self.enqueuePendingNotification(data: data, centrals: centrals, context: context)
            }
        }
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
        spoolEnqueuedAt: Date? = nil
    ) -> Bool {
        guard !isPanicSuspended else { return false }

        // Retry buffers retain bytes without the authenticated link binding.
        // A presence hint can only go out immediately on its proven link.
        guard packet.type != MessageType.announceV2.rawValue else { return false }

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

        // Fast path when no physical links are active: skip ingress SHA-256,
        // binding dictionaries, and fanout planning; delegate the spooling
        // decision to the planner so both paths share the exact same rule.
        if connectedStates.isEmpty && subscribedCentrals.isEmpty {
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
                        ingressPeerID: extraExcludedPeerID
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
        let centralIDs = subscribedCentrals.map { $0.identifier.uuidString }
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
            centralNotifyLimits: subscribedCentrals.map { $0.maximumUpdateValueLength },
            ingressRecord: ingressRecord,
            excludedLinks: excludedPeerLinks,
            peripheralPeerBindings: peripheralPeerBindings,
            centralPeerBindings: centralSnapshot.peerIDsByCentralUUID,
            preferredPeripheralPerPeer: linkBindings.preferredPeripheralBindings,
            directAnnounceTTL: messageTTL,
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
                requireNoiseAuthenticatedPeerLink: requireNoiseAuthenticatedPeerLink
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
                ingressPeerID: extraExcludedPeerID ?? ingressRecord?.peerID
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
                    writeOrEnqueue(data, to: s.peripheral, characteristic: ch, priority: outboundPriority)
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
                    notifyOrEnqueueOnBLEQueue(
                        data: data,
                        centrals: targets,
                        characteristic: ch,
                        context: context
                    )
                }
            }
        }
        if requireDirectPeerLink || requireNoiseAuthenticatedPeerLink { return acceptedByPhysicalLink }
        return !plan.selectedLinks.peripheralIDs.isEmpty || !plan.selectedLinks.centralIDs.isEmpty
    }

    /// One frame on one physical link. The engine caller has checked the
    /// link's owner. Serialize the physical check and write on bleQueue, with
    /// no async queue, retries, fanout, source route or fragment fallback.
    @discardableResult
    func sendImmediateBLEFrame(_ packet: BitchatPacket, over link: BLEIngressLinkID) -> Bool {
        guard !isPanicSuspended, packet.route == nil,
              let data = packet.toBinaryData(padding: false) else { return false }
        return readLinkState { store in
            guard !isPanicSuspended else { return false }
            switch link {
            case .peripheral(let id):
                guard let state = store.state(forPeripheralID: id), state.isConnected,
                      let characteristic = state.characteristic,
                      !pendingPeripheralWrites.peripheralIDs.contains(id),
                      state.peripheral.canSendWriteWithoutResponse,
                      data.count <= state.peripheral.maximumWriteValueLength(for: .withoutResponse)
                else { return false }
                state.peripheral.writeValue(data, for: characteristic, type: .withoutResponse)
                return true
            case .central(let id):
                guard let central = store.subscribedCentrals.first(where: { $0.identifier.uuidString == id }),
                      let characteristic,
                      !pendingNotifications.hasPendingNotification(for: { $0.identifier.uuidString == id }),
                      data.count <= central.maximumUpdateValueLength else { return false }
                return peripheralManager?.updateValue(
                    data, for: characteristic, onSubscribedCentrals: [central]
                ) == true
            }
        }
    }

    /// The proof and hint are admitted on the engine in the same order they
    /// must appear on the radio. Keep the generation live through admission.
    func sendPresenceFrame(
        _ packet: BitchatPacket, to peer: PeerID, generation: UUID, over link: BLEIngressLinkID
    ) -> Bool {
        guard rotatingPresenceEnabled, !isPanicSuspended,
              packet.ttl == 1, packet.route == nil,
              currentNoiseAuthenticatedLinks(to: peer).contains(link) else { return false }
        return noiseService.withCurrentSessionGeneration(for: peer, expected: generation) {
            #if DEBUG
            if let admit = _test_presenceAdmission { return admit(link, packet) }
            #endif
            return sendImmediateBLEFrame(packet, over: link)
        } == true
    }

    // Directed send helper (unicast to a specific peerID) without altering packet contents
    @discardableResult
    func sendPacketDirected(
        _ packet: BitchatPacket,
        to peerID: PeerID,
        requireDirectPeerLink: Bool = false,
        requireNoiseAuthenticatedPeerLink: Bool = false
    ) -> Bool {
        guard packet.type != MessageType.announceV2.rawValue else { return false }
        #if DEBUG
        _test_onOutboundPacket?(packet)
        #endif
        guard let data = packet.toBinaryData(padding: false) else { return false }
        return sendOnAllLinks(
            packet: packet,
            data: data,
            pad: false,
            directedOnlyPeer: peerID,
            requireDirectPeerLink: requireDirectPeerLink,
            requireNoiseAuthenticatedPeerLink: requireNoiseAuthenticatedPeerLink
        )
    }

    // MARK: - Directed store-and-forward
    private func spoolDirectedPacket(
        _ packet: BitchatPacket,
        recipientPeerID: PeerID,
        precomputedMessageID: String? = nil,
        enqueuedAt: Date = Date(),
        ingressPeerID: PeerID? = nil
    ) {
        let msgID = precomputedMessageID ?? BLEOutboundPacketPolicy.messageID(for: packet)
        onEngine {
            if self.pendingDirectedRelays.enqueue(
                packet: packet,
                recipient: recipientPeerID,
                messageID: msgID,
                enqueuedAt: enqueuedAt,
                ingressPeerID: ingressPeerID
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
            for entry in toSend {
                self.broadcastPacket(
                    entry.packet,
                    extraExcludedPeerID: entry.ingressPeerID,
                    spoolEnqueuedAt: entry.enqueuedAt
                )
            }
        }
    }
}
