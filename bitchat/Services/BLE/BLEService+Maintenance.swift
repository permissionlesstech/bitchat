import BitFoundation
import BitLogger
import CoreBluetooth
import Foundation

extension BLEService {
    // MARK: Consolidated Maintenance
    
    func performMaintenance() {
        guard !isPanicSuspended else { return }
        maintenanceCounter += 1
        let now = Date()
        lastMaintenanceAt = now

        let hasActiveLinks = linkStateStore.hasActiveLinks
        let (connectedCount, hasNoPeers) = peerRegistry.read { ($0.connectedCount, $0.isEmpty) }
        let elapsed = announceThrottle.elapsed(since: now)
        let recentSeen = recentTrafficTracker.hasTraffic(within: 5.0, now: now)
        let plan = BLEMaintenancePolicy.plan(
            cycle: maintenanceCounter,
            connectedCount: connectedCount,
            elapsedSinceLastAnnounce: elapsed,
            hasRecentTraffic: recentSeen
        )

        // Announces travel over GATT writes/notifications; when no physical
        // peripheral or subscribed central exists, skip signing and encoding.
        // New connections immediately trigger a forced announce on subscribe.
        if plan.shouldSendAnnounce && hasActiveLinks {
            sendAnnounce(forceSend: true)
        }

        if plan.shouldEnsureAdvertising {
            // Ensure we're advertising as peripheral
            ensurePeripheralAdvertisingIfPoweredOn()
        }

        // Prune expired background pending connects before scanning/queueing.
        radio.pruneExpiredPendingConnects(now: now)
        
        // Update scanning duty-cycle based on connectivity
        radio.updateScanningDutyCycle(connectedCount: connectedCount)
        radio.updateRSSIThreshold(connectedCount: connectedCount)

        // Drain the connection candidate queue only when candidates exist.
        if radio.candidateCount > 0 {
            radio.tryConnectFromQueue()
        }
        
        // Check peer connectivity only when peers or remote topology nodes exist
        // (ignoring our own self-entry so idle maintenance stops dispatching after
        // the last peer expires).
        if !hasNoPeers || meshTopology.hasRemoteNodes(excluding: myPeerID.routingData) {
            checkPeerConnectivity()
        }
        
        // Every 3 cycles (~15s active): cleanup & fragment stall recovery.
        if plan.shouldRunCleanup {
            performCleanup()
        }

        // Attempt to flush any spooled directed messages periodically when links exist.
        if plan.shouldFlushDirectedSpool && hasActiveLinks {
            flushDirectedSpool()
        }

        // Periodically attempt to drain pending notifications and writes as backup
        // in case callbacks are missed or delayed.
        drainPendingNotificationsIfPossible()
        drainAllPendingWrites()

        // Adapt maintenance wakeup cadence to idle vs active mesh state.
        let isIdle = isCompletelyIdle(hasActiveLinks: hasActiveLinks, hasNoPeers: hasNoPeers)
        updateMaintenanceCadence(isIdle: isIdle)
        
        // Reset counter to prevent overflow
        if plan.shouldResetCounter {
            maintenanceCounter = 0
        }
    }
    
    #if os(iOS)
    /// Catch-up maintenance for background wake windows (bleQueue-confined).
    /// Rate-limited to the normal maintenance cadence so a burst of inbound
    /// packets during one wake still runs at most one extra pass.
    func performBackgroundWakeMaintenanceIfStale() {
        guard meshBackgroundEnabled,
              !isAppActive,
              Date().timeIntervalSince(lastMaintenanceAt) >= TransportConfig.bleMaintenanceInterval else { return }
        performMaintenance()
    }
    #endif

    func checkPeerConnectivity() {
        // Maintenance ticks on bleQueue; connectivity reconciliation reads
        // the engine-owned bindings, so it rides an engine slot.
        messageQueue.async { [weak self] in
            self?.checkPeerConnectivityOnEngine()
        }
    }

    func checkPeerConnectivityOnEngine() {
        let now = Date()
        let peerIDsForLinkState: [PeerID] = peerRegistry.peerIDs
        let connectedPeripheralIDs = readLinkState { store in
            Set(store.peripherals.compactMap { $0.value.isConnected ? $0.key : nil })
        }
        var cachedLinkStates: [PeerID: BLEDirectLinkState] = [:]
        cachedLinkStates.reserveCapacity(peerIDsForLinkState.count)
        for peerID in peerIDsForLinkState {
            let hasPeripheral = linkBindings.preferredPeripheralUUID(for: peerID)
                .map { connectedPeripheralIDs.contains($0) } ?? false
            cachedLinkStates[peerID] = BLEDirectLinkState(
                hasPeripheral: hasPeripheral,
                hasCentral: linkBindings.hasCentral(boundTo: peerID)
            )
        }
        
        let changes = peerRegistry.mutate {
            $0.reconcileConnectivity(now: now, linkStates: cachedLinkStates)
        }
        for removedPeer in changes.removedPeers {
            SecureLogger.debug("🗑️ Removing stale peer after reachability window: \(removedPeer.peerID.id.prefix(8))… (\(removedPeer.nickname))", category: .ble)
            gossipSyncManager?.expireStaleAnnouncementForPeer(removedPeer.peerID)
        }
        
        // Update UI if there were direct disconnections or offline removals
        if !changes.disconnectedPeerIDs.isEmpty || !changes.removedPeers.isEmpty {
            notifyUI { [weak self] in
                guard let self else { return }
                
                // Get current peer list (after removal)
                let currentPeerIDs = self.peerRegistry.peerIDs
                
                for peerID in changes.disconnectedPeerIDs {
                    self.deliverTransportEvent(.peerDisconnected(peerID))
                }
                // Publish snapshots so UnifiedPeerService updates connection/reachability icons
                self.requestPeerDataPublish()
                self.deliverTransportEvent(.peerListUpdated(currentPeerIDs))
            }
        }
        
        // Refresh local topology to keep our own entry fresh and sync any changes
        refreshLocalTopology()
        // Prune stale topology nodes (using safe retention window)
        meshTopology.prune(olderThan: 60.0)
    }
    
    func performCleanup() {
        let now = Date()

        // Admission expiry is a visible transfer failure, never a silent
        // eviction. The registry delivers notifications after releasing its
        // lock, so this maintenance pass cannot deadlock a concurrent cancel.
        privateMediaTransferAdmissions.prune(now: now)
        
        // Clean old processed messages efficiently
        messageDeduplicator.cleanup()
        
        // Clean old connection timeout backoff entries (> window)
        let timeoutCutoff = now.addingTimeInterval(-TransportConfig.bleConnectTimeoutBackoffWindowSeconds)
        radio.pruneConnectionTimeouts(before: timeoutCutoff)

        // Consolidate all engine-owned cleanup into a single messageQueue dispatch
        // instead of four separate async hops per cleanup cycle.
        messageQueue.async { [weak self] in
            guard let self else { return }
            if !self.fragmentAssemblyBuffer.isEmpty {
                let fragmentCutoff = now.addingTimeInterval(-TransportConfig.bleFragmentLifetimeSeconds)
                let fragmentMaxAgeCutoff = now.addingTimeInterval(-TransportConfig.bleFragmentMaxLifetimeSeconds)
                self.fragmentAssemblyBuffer.removeExpired(
                    before: fragmentCutoff,
                    startedBefore: fragmentMaxAgeCutoff
                )
                let stalledFragmentIDs = self.fragmentAssemblyBuffer.stalledBroadcastFragmentIDs(
                    stalledAfter: TransportConfig.bleFragmentResyncStallSeconds,
                    retryAfter: TransportConfig.bleFragmentResyncRetrySeconds,
                    now: now
                )
                if !stalledFragmentIDs.isEmpty {
                    // GossipSyncManager serializes on its own internal queue.
                    self.gossipSyncManager?.requestMissingFragments(fragmentIDs: stalledFragmentIDs)
                }
            }

            self.sourceRouteFailures.prune()
            self.pendingNoiseSessionQueues.pruneExpiredPrivateMessages(now: now)
            self.scheduledRelays.removeAllIfOverCapacity(512)

            if !self.ingressLinks.isEmpty {
                let ingressCutoff = now.addingTimeInterval(-TransportConfig.bleIngressRecordLifetimeSeconds)
                self.ingressLinks.prune(before: ingressCutoff)
            }
            self.pendingDirectedRelays.pruneExpired(
                now: now,
                window: TransportConfig.bleDirectedSpoolWindowSeconds
            )

            if !self.selfBroadcastTracker.isEmpty {
                let dedupCutoff = now.addingTimeInterval(-TransportConfig.messageDedupMaxAgeSeconds)
                self.selfBroadcastTracker.prune(before: dedupCutoff)
            }
        }
    }

}
