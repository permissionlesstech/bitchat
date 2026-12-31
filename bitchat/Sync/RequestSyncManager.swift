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
import Synchronization

/// Manages outgoing sync requests and validates incoming responses.
///
/// Allows attributing RSR (Request-Sync Response) packets to specific peers
/// that we have actively requested sync from.
final class RequestSyncManager {

    private struct PendingRequest {
        let requestedAt: TimeInterval
        var lastActivityAt: TimeInterval
    }

    private struct ClockBox: @unchecked Sendable {
        let now: () -> TimeInterval
    }

    private struct State {
        var pendingRequests: [PeerID: PendingRequest] = [:]
        var lastBroadcastRequest: TimeInterval?
        var clock: ClockBox
    }

    private let state: Mutex<State>
    private let responseWindow: TimeInterval
    private let maxResponseLifetime: TimeInterval

    init(
        responseWindow: TimeInterval = 30.0,
        maxResponseLifetime: TimeInterval = 300.0,
        now: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 }
    ) {
        self.responseWindow = responseWindow
        self.maxResponseLifetime = max(responseWindow, maxResponseLifetime)
        self.state = Mutex(State(clock: ClockBox(now: now)))
    }

    /// Register that we are sending a sync request to a peer.
    /// - Parameter peerID: The peer we are requesting sync from
    func registerRequest(to peerID: PeerID) {
        let now = state.withLock { $0.clock }.now()
        state.withLock { state in
            state.pendingRequests[peerID] = PendingRequest(requestedAt: now, lastActivityAt: now)
        }
        SecureLogger.debug("Registering sync request to \(peerID.id.prefix(8))…", category: .sync)
    }

    /// Register that we are broadcasting a link-local sync request during discovery.
    func registerBroadcastRequest() {
        let now = state.withLock { $0.clock }.now()
        state.withLock { state in
            state.lastBroadcastRequest = now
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

        let currentTime = state.withLock { $0.clock }.now()
        let responseWindow = self.responseWindow
        let maxResponseLifetime = self.maxResponseLifetime
        enum Evaluation {
            case accepted
            case expired
            case unsolicited
        }
        let outcome: Evaluation = state.withLock { state in
            if var entry = state.pendingRequests[peerID] {
                if currentTime - entry.lastActivityAt <= responseWindow,
                   currentTime - entry.requestedAt <= maxResponseLifetime {
                    if recordActivity, currentTime > entry.lastActivityAt {
                        entry.lastActivityAt = currentTime
                        state.pendingRequests[peerID] = entry
                    }
                    return .accepted
                }
            }
            if let broadcastRequestTime = state.lastBroadcastRequest,
               currentTime - broadcastRequestTime <= responseWindow {
                return .accepted
            }
            return (state.pendingRequests[peerID] != nil || state.lastBroadcastRequest != nil)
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
        let currentTime = state.withLock { $0.clock }.now()
        let responseWindow = self.responseWindow
        let maxResponseLifetime = self.maxResponseLifetime
        state.withLock { state in
            guard var entry = state.pendingRequests[peerID],
                  currentTime - entry.lastActivityAt <= responseWindow,
                  currentTime - entry.requestedAt <= maxResponseLifetime,
                  currentTime > entry.lastActivityAt else {
                return
            }
            entry.lastActivityAt = currentTime
            state.pendingRequests[peerID] = entry
        }
    }

    /// Periodic cleanup of expired requests
    func cleanup() {
        let now = state.withLock { $0.clock }.now()
        let responseWindow = self.responseWindow
        let maxResponseLifetime = self.maxResponseLifetime
        let removed: Int = state.withLock { state in
            let originalCount = state.pendingRequests.count
            state.pendingRequests = state.pendingRequests.filter { _, entry in
                now - entry.lastActivityAt <= responseWindow
                    && now - entry.requestedAt <= maxResponseLifetime
            }
            if let broadcast = state.lastBroadcastRequest, now - broadcast > responseWindow {
                state.lastBroadcastRequest = nil
            }
            return originalCount - state.pendingRequests.count
        }
        if removed > 0 {
            SecureLogger.debug("Cleaned up \(removed) expired sync requests", category: .sync)
        }
    }

    func removeAll() {
        state.withLock { state in
            state = State()
        }
    }

    #if DEBUG
    var debugPendingRequestCount: Int {
        state.withLock { $0.pendingRequests.count }
    }

    func _test_overrideClock(_ clock: @escaping () -> TimeInterval) {
        let box = ClockBox(now: clock)
        state.withLock { $0.clock = box }
    }
    #endif
}
