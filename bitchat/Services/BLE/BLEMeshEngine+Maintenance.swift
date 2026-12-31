import BitFoundation
import BitLogger
import Foundation

extension BLEMeshEngine {
    // MARK: Engine Maintenance & Cleanup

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

    func performCleanup(now: Date = Date()) {
        // Admission expiry is a visible transfer failure, never a silent
        // eviction. The registry delivers notifications after releasing its
        // lock, so this maintenance pass cannot deadlock a concurrent cancel.
        privateMediaTransferAdmissions.prune(now: now)

        // Clean old processed messages efficiently
        messageDeduplicator.cleanup()

        // Clean old connection timeout backoff entries (> window) on bleQueue
        let timeoutCutoff = now.addingTimeInterval(-TransportConfig.bleConnectTimeoutBackoffWindowSeconds)
        linkLayer.pruneConnectionTimeouts(before: timeoutCutoff)

        // Consolidate all engine-owned cleanup into a single messageQueue dispatch
        // instead of four separate async hops per cleanup cycle.
        messageQueue.async { [weak self] in
            guard let self else { return }
            if !self.fragmentAssemblyBuffer.isEmpty {
                let fragmentCutoff = now.addingTimeInterval(-TransportConfig.bleFragmentLifetimeSeconds)
                self.fragmentAssemblyBuffer.removeExpired(before: fragmentCutoff)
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

            // The board sync also prunes, but it runs only with a peer in range.
            self.boardStore.pruneExpired()
        }
    }
}
