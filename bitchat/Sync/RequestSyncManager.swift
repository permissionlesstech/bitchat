//
// RequestSyncManager.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import BitLogger
import BitFoundation

/// Manages outgoing sync requests and validates incoming responses.
///
/// Allows attributing RSR (Request-Sync Response) packets to specific peers
/// that we have actively requested sync from.
final class RequestSyncManager {

    private struct PendingRequest {
        let requestedAt: TimeInterval
        var lastActivityAt: TimeInterval
    }

    private let lock = NSLock()
    private var pendingRequests: [PeerID: PendingRequest] = [:]
    private var lastBroadcastRequest: TimeInterval?
    private let responseWindow: TimeInterval
    private let maxResponseLifetime: TimeInterval
    private var now: () -> TimeInterval

    init(
        responseWindow: TimeInterval = 30.0,
        maxResponseLifetime: TimeInterval = 300.0,
        now: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 }
    ) {
        self.responseWindow = responseWindow
        self.maxResponseLifetime = max(responseWindow, maxResponseLifetime)
        self.now = now
    }

    /// Register that we are sending a sync request to a peer.
    /// - Parameter peerID: The peer we are requesting sync from
    func registerRequest(to peerID: PeerID) {
        let now = lock.withLock { self.now }()
        lock.withLock {
            pendingRequests[peerID] = PendingRequest(requestedAt: now, lastActivityAt: now)
        }
        SecureLogger.debug("Registering sync request to \(peerID.id.prefix(8))…", category: .sync)
    }

    /// Register that we are broadcasting a link-local sync request during discovery.
    func registerBroadcastRequest() {
        let now = lock.withLock { self.now }()
        lock.withLock {
            lastBroadcastRequest = now
        }
        SecureLogger.debug("Registering broadcast sync request", category: .sync)
    }

    /// Check if a packet from a peer is a valid response to a sync request.
    ///
    /// Unicast sync windows slide on active RSR arrivals up to `maxResponseLifetime`
    /// so multi-fragment synced media (~60s for 1 MiB over BLE) is not cut off mid-stream,
    /// while discovery broadcast windows stay strictly bounded to `responseWindow`.
    func isValidResponse(
        from peerID: PeerID,
        isRSR: Bool,
        recordActivity: Bool = true
    ) -> Bool {
        guard isRSR else { return false }

        let currentTime = lock.withLock { self.now }()
        enum Evaluation {
            case accepted
            case expired
            case unsolicited
        }
        let outcome: Evaluation = lock.withLock {
            if var entry = pendingRequests[peerID] {
                if currentTime - entry.lastActivityAt <= responseWindow,
                   currentTime - entry.requestedAt <= maxResponseLifetime {
                    if recordActivity, currentTime > entry.lastActivityAt {
                        entry.lastActivityAt = currentTime
                        pendingRequests[peerID] = entry
                    }
                    return .accepted
                }
            }
            if let broadcastRequestTime = lastBroadcastRequest,
               currentTime - broadcastRequestTime <= responseWindow {
                return .accepted
            }
            return (pendingRequests[peerID] != nil || lastBroadcastRequest != nil)
                ? .expired
                : .unsolicited
        }
        switch outcome {
        case .accepted:
            return true
        case .expired:
            SecureLogger.warning("Received RSR packet from \(peerID.id.prefix(8))… outside of response window", category: .security)
            return false
        case .unsolicited:
            SecureLogger.warning("Received unsolicited RSR packet from \(peerID.id.prefix(8))…", category: .security)
            return false
        }
    }

    /// Advances `lastActivityAt` for an active unicast sync request once an
    /// incoming RSR packet has passed ingress, duplicate, and payload validation.
    func recordResponseActivity(from peerID: PeerID) {
        let currentTime = lock.withLock { self.now }()
        lock.withLock {
            guard var entry = pendingRequests[peerID],
                  currentTime - entry.lastActivityAt <= responseWindow,
                  currentTime - entry.requestedAt <= maxResponseLifetime,
                  currentTime > entry.lastActivityAt else {
                return
            }
            entry.lastActivityAt = currentTime
            pendingRequests[peerID] = entry
        }
    }

    /// Periodic cleanup of expired requests
    func cleanup() {
        let now = lock.withLock { self.now }()
        let removed: Int = lock.withLock {
            let originalCount = pendingRequests.count
            pendingRequests = pendingRequests.filter { _, entry in
                now - entry.lastActivityAt <= responseWindow
                    && now - entry.requestedAt <= maxResponseLifetime
            }
            if let broadcast = lastBroadcastRequest, now - broadcast > responseWindow {
                lastBroadcastRequest = nil
            }
            return originalCount - pendingRequests.count
        }
        if removed > 0 {
            SecureLogger.debug("Cleaned up \(removed) expired sync requests", category: .sync)
        }
    }

    #if DEBUG
    var debugPendingRequestCount: Int {
        lock.withLock { pendingRequests.count }
    }

    func _test_overrideClock(_ clock: @escaping () -> TimeInterval) {
        lock.withLock { self.now = clock }
    }
    #endif
}
