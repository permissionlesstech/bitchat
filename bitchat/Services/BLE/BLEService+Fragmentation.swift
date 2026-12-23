import BitFoundation
import BitLogger
import CoreBluetooth
@preconcurrency import Dispatch
import Foundation

extension BLEService {
    // MARK: Fragmentation (Required for messages > BLE MTU)
    
    @discardableResult
    func sendFragmentedPacket(
        _ packet: BitchatPacket,
        pad: Bool,
        maxChunk: Int? = nil,
        directedOnlyPeer: PeerID? = nil,
        transferId: String? = nil,
        requireDirectPeerLink: Bool = false,
        requireNoiseAuthenticatedPeerLink: Bool = false,
        requiresPrivateMediaAdmission: Bool = false
    ) -> Bool {
        let request = BLEOutboundFragmentTransferRequest(
            packet: packet,
            pad: pad,
            maxChunk: maxChunk,
            directedPeer: directedOnlyPeer,
            transferId: transferId,
            requireDirectPeerLink: requireDirectPeerLink,
            requireNoiseAuthenticatedPeerLink: requireNoiseAuthenticatedPeerLink
        )

        let result: BLEOutboundFragmentTransferScheduler.SubmitResult? = onEngine {
            if requiresPrivateMediaAdmission {
                guard let transferId else { return nil }
                // This lock is taken while the scheduler is already
                // engine-confined. Cancellation takes the admission lock
                // synchronously but never waits on the engine, avoiding
                // lock inversion while giving submit/cancel one linear order.
                return privateMediaTransferAdmissions.withActive(transferId) {
                    outboundFragmentTransfers.submit(
                        request,
                        maxConcurrentTransfers: TransportConfig.bleMaxConcurrentTransfers
                    )
                }
            }
            return outboundFragmentTransfers.submit(
                request,
                maxConcurrentTransfers: TransportConfig.bleMaxConcurrentTransfers
            )
        }
        guard let result else {
            if let transferId, requiresPrivateMediaAdmission {
                privateMediaTransferAdmissions.finish(transferId)
            }
            return false
        }
        if let transferId, requiresPrivateMediaAdmission {
            // The scheduler now owns normal cancellation (active or pending).
            privateMediaTransferAdmissions.finish(transferId)
        }
        return handleFragmentTransferSubmitResult(result)
    }

    @discardableResult
    func handleFragmentTransferSubmitResult(_ result: BLEOutboundFragmentTransferScheduler.SubmitResult) -> Bool {
        switch result {
        case let .start(request, reservedTransferId):
            return startFragmentedPacket(request, reservedTransferId: reservedTransferId)

        case let .queued(_, transferId, _):
            if let transferId {
                SecureLogger.debug("🚦 Queued media transfer \(transferId.prefix(8))… waiting for slot", category: .ble)
            } else {
                SecureLogger.debug("🚦 Queued fragment transfer waiting for slot", category: .ble)
            }
            return false

        case let .rejectedStrict(_, transferId):
            SecureLogger.debug(
                "🚫 Strict directed fragment transfer \(transferId?.prefix(8) ?? "?")… rejected while scheduler busy",
                category: .ble
            )
            return false

        case let .droppedDuplicate(_, activeTransferId):
            SecureLogger.debug(
                "🔁 Skipping duplicate outbound transfer — same content already in flight as \(activeTransferId?.prefix(8) ?? "?")…",
                category: .ble
            )
            return false
        }
    }

    @discardableResult
    func startFragmentedPacket(
        _ request: BLEOutboundFragmentTransferRequest,
        reservedTransferId: String?
    ) -> Bool {
        let releaseReservedSlot: (String) -> Void = { [weak self] id in
            guard let self = self else { return }
            TransferProgressManager.shared.cancel(id: id)
            messageQueue.async { [weak self] in
                guard let self else { return }
                let pauseToken = self.outboundFragmentTransfers.scanPauseToken(for: id)
                if self.outboundFragmentTransfers.releaseReservation(id) != nil,
                   let pauseToken {
                    self.bleQueue.async { [weak self] in
                        self?.radio.endFragmentScanPause(token: pauseToken)
                    }
                }
            }
            self.messageQueue.async { [weak self] in
                self?.startNextPendingTransferIfNeeded()
            }
        }

        guard let plan = BLEOutboundFragmentPlanner.makePlan(
            for: request,
            defaultChunkSize: defaultFragmentSize,
            bleMaxMTU: bleMaxMTU
        ) else {
            if let id = reservedTransferId {
                releaseReservedSlot(id)
            }
            return false
        }

        // Lightweight pacing to reduce floods and allow BLE buffers to drain.
        // Pause scanning during long fragment trains to save battery and keep
        // it paused via BLERadioController until overlapping transfers finish.
        let pauseToken: UUID? = plan.shouldPauseScanning ? UUID() : nil
        let pauseDuration = Double(min(
            TransportConfig.bleExpectedWriteMaxMs,
            plan.totalFragments * TransportConfig.bleExpectedWritePerFragmentMs
        )) / 1_000.0

        let transferIdentifier: String?
        if let id = reservedTransferId {
            let activated: Bool = onEngine {
                let didActivate = self.outboundFragmentTransfers.activateReservedTransfer(
                    id: id,
                    totalFragments: plan.totalFragments,
                    workItems: [],
                    scanPauseToken: pauseToken
                )
                if didActivate, let pauseToken {
                    self.bleQueue.async { [weak self] in
                        self?.radio.beginFragmentScanPause(token: pauseToken, duration: pauseDuration)
                    }
                }
                return didActivate
            }
            // Cancellation may remove the reservation between submit and plan
            // construction. Treat that as cancellation, not as permission to
            // schedule an untracked fragment train.
            guard activated else { return false }
            TransferProgressManager.shared.start(id: id, totalFragments: plan.totalFragments)
            transferIdentifier = id
        } else {
            if let pauseToken {
                bleQueue.async { [weak self] in
                    self?.radio.beginFragmentScanPause(token: pauseToken, duration: pauseDuration)
                }
            }
            transferIdentifier = nil
        }

        let sendFragment: (BitchatPacket) -> Bool = { [weak self] fragmentPacket in
            guard let self else { return false }
            if request.requireDirectPeerLink, let directedPeer = request.directedPeer {
                return self.sendPacketDirected(
                    fragmentPacket,
                    to: directedPeer,
                    requireDirectPeerLink: true,
                    requireNoiseAuthenticatedPeerLink: request.requireNoiseAuthenticatedPeerLink
                )
            }
            if let route = request.packet.route, !route.isEmpty, let nextHop = request.directedPeer {
                return self.sendPacketDirected(fragmentPacket, to: nextHop)
            }
            self.broadcastPacket(fragmentPacket)
            return true
        }

        let endUntrackedScanPauseIfNeeded: () -> Void = { [weak self] in
            guard transferIdentifier == nil, let pauseToken else { return }
            self?.bleQueue.async { [weak self] in
                self?.radio.endFragmentScanPause(token: pauseToken)
            }
        }

        // Strict courier handoff is transactional at the fragment-admission
        // boundary: every fragment must enter the intended authenticated
        // link or its bounded retry queue before the durable owner may commit.
        // A partial train is harmlessly abandoned and the envelope stays
        // retryable with a fresh fragment ID on the next encounter.
        if request.requireDirectPeerLink {
            defer { endUntrackedScanPauseIfNeeded() }
            let admitted = plan.fragmentPackets.allSatisfy { fragmentPacket in
                guard sendFragment(fragmentPacket) else { return false }
                if let transferId = transferIdentifier {
                    markFragmentSent(transferId: transferId)
                }
                return true
            }
            guard admitted else {
                if let id = reservedTransferId {
                    releaseReservedSlot(id)
                }
                return false
            }
            return true
        }

        let fragments = plan.fragmentPackets
        guard !fragments.isEmpty else {
            endUntrackedScanPauseIfNeeded()
            return true
        }
        let spacingSeconds = Double(plan.spacingMs) / 1_000.0

        // Drive the fragment train with a single self-chaining timer instead of
        // allocating and arming O(totalFragments) DispatchWorkItems upfront.
        func scheduleNext(at index: Int, delay: TimeInterval) {
            let workItem = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                if let transferId = transferIdentifier {
                    let isActive = onEngine { self.outboundFragmentTransfers.isActive(transferId) }
                    guard isActive else { return }
                }
                let fragmentPacket = fragments[index]
                if request.packet.type != MessageType.requestSync.rawValue,
                   fragmentPacket.recipientID == nil || fragmentPacket.recipientID?.allSatisfy({ $0 == 0xFF }) == true {
                    self.gossipSyncManager?.onPublicPacketSeen(fragmentPacket)
                }
                _ = sendFragment(fragmentPacket)
                if let transferId = transferIdentifier {
                    self.markFragmentSent(transferId: transferId)
                }
                let nextIndex = index + 1
                if nextIndex < fragments.count {
                    scheduleNext(at: nextIndex, delay: spacingSeconds)
                } else {
                    endUntrackedScanPauseIfNeeded()
                }
            }

            if let transferId = transferIdentifier {
                let updateWorkItem: @Sendable () -> Void = { [weak self] in
                    _ = self?.outboundFragmentTransfers.updateWorkItems([workItem], for: transferId)
                }
                if DispatchQueue.getSpecific(key: messageQueueKey) != nil {
                    updateWorkItem()
                } else {
                    messageQueue.async(execute: updateWorkItem)
                }
            }
            engineScheduler.schedule(after: delay, execute: workItem)
        }

        scheduleNext(at: 0, delay: 0)
        return true
    }

    func markFragmentSent(transferId: String) {
        let work: @Sendable () -> Void = { [weak self] in
            guard let self = self else { return }

            let pauseToken = self.outboundFragmentTransfers.scanPauseToken(for: transferId)
            switch self.outboundFragmentTransfers.markFragmentSent(transferId: transferId) {
            case .progress, .complete:
                TransferProgressManager.shared.recordFragmentSent(id: transferId)

            case .missing:
                return
            }

            if !self.outboundFragmentTransfers.isActive(transferId) {
                if let pauseToken {
                    self.bleQueue.async { [weak self] in
                        self?.radio.endFragmentScanPause(token: pauseToken)
                    }
                }
                self.messageQueue.async { [weak self] in
                    self?.startNextPendingTransferIfNeeded()
                }
            }
        }
        if DispatchQueue.getSpecific(key: messageQueueKey) != nil {
            work()
        } else {
            messageQueue.async(execute: work)
        }
    }

    func startNextPendingTransferIfNeeded() {
        let results = onEngine {
            outboundFragmentTransfers.reservePendingStarts(maxConcurrentTransfers: TransportConfig.bleMaxConcurrentTransfers)
        }

        for result in results {
            messageQueue.async { [weak self] in
                self?.handleFragmentTransferSubmitResult(result)
            }
        }
    }
    
    func handleFragment(
        _ packet: BitchatPacket,
        from peerID: PeerID,
        boundPeerID: PeerID? = nil
    ) -> Bool {
        if DispatchQueue.getSpecific(key: messageQueueKey) != nil {
            return fragmentHandler.handle(packet, from: peerID, boundPeerID: boundPeerID)
        } else {
            return onEngine {
                fragmentHandler.handle(packet, from: peerID, boundPeerID: boundPeerID)
            }
        }
    }

    /// Builds the fragment handler environment. All queue hops stay here so
    /// `BLEFragmentHandler` remains queue-agnostic and synchronously testable.
    func makeFragmentHandlerEnvironment() -> BLEFragmentHandlerEnvironment {
        BLEFragmentHandlerEnvironment(
            localPeerID: { [weak self] in
                self?.myPeerID ?? PeerID(str: "")
            },
            trackPacketSeen: { [weak self] packet in
                self?.gossipSyncManager?.onPublicPacketSeen(packet)
            },
            appendFragment: { [weak self] header in
                guard let self = self else {
                    return .stored(header: header, started: false)
                }
                return onEngine {
                    self.fragmentAssemblyBuffer.append(header, maxInFlightAssemblies: self.maxInFlightAssemblies)
                }
            },
            isAcceptedIngressPayload: { [weak self] packet, validationPeerID, assemblyStartedAt in
                guard let self else { return false }
                let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
                let validationNowMs = BLEFragmentHandler.effectiveValidationNowMs(
                    for: packet,
                    assemblyStartedAt: assemblyStartedAt,
                    nowMs: nowMs
                )
                return self.isAcceptedIngressPayload(packet, from: validationPeerID, nowMs: validationNowMs)
            },
            processReassembledPacket: { [weak self] packet, peerID in
                self?.handleReceivedPacket(
                    packet,
                    from: peerID,
                    isReassembledFromFragments: true
                )
            },
            purgeCorruptedBroadcastStream: { [weak self] key in
                self?.gossipSyncManager?.removeFragments(forKey: key)
            },
            isValidSyncResponder: { [weak self] peerID in
                self?.requestSyncManager.isValidResponse(from: peerID, isRSR: true) ?? false
            },
            isAcceptedPrevalidatedRSRPayload: { [weak self] packet, validationPeerID in
                self?.isAcceptedPrevalidatedRSRPayload(packet, from: validationPeerID) ?? false
            }
        )
    }

    private func isAcceptedPrevalidatedRSRPayload(_ packet: BitchatPacket, from peerID: PeerID) -> Bool {
        switch BLEIngressPacketGuard.validatePayload(
            packet,
            from: peerID,
            isValidSyncResponse: { _ in true }
        ) {
        case .success:
            if packet.isRSR {
                logValidRSR(from: peerID)
            }
            return true
        case .failure(.invalidRSR(let peerID)):
            SecureLogger.warning("Invalid or unsolicited RSR packet from \(peerID.id.prefix(8))… - rejecting", category: .security)
            return false
        case .failure(.timestampSkew(let peerID, let skewMs, let maxSkewMs)):
            SecureLogger.warning("Packet timestamp skewed by \(skewMs)ms (max \(maxSkewMs)ms) from \(peerID.id.prefix(8))…", category: .security)
            return false
        case .failure(.selfLoopback), .failure(.directSenderMismatch), .failure(.foreignRequestSync):
            return false
        }
    }
    
}
