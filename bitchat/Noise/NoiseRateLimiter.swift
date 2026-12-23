//
// NoiseRateLimiter.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitLogger
import BitFoundation
import Foundation
import Synchronization

final class NoiseRateLimiter {
    private struct SlidingWindow {
        private struct Entry {
            let at: ContinuousClock.Instant
            var peerID: PeerID?
        }

        private var entries: [Entry] = []
        private var head: Int = 0
        private(set) var countsByPeer: [PeerID: Int] = [:]

        private var globalCount: Int { entries.count - head }

        mutating func trim(now: ContinuousClock.Instant, window: Duration) {
            while head < entries.count && entries[head].at.duration(to: now) >= window {
                if let peerID = entries[head].peerID {
                    decrementPeerCount(peerID)
                }
                entries[head].peerID = nil
                head += 1
            }
            guard head > 0 else { return }
            if head == entries.count {
                entries.removeAll(keepingCapacity: true)
                head = 0
            } else if head >= 64 && head * 2 >= entries.count {
                entries.removeFirst(head)
                head = 0
            }
        }

        mutating func allow(
            peerID: PeerID,
            now: ContinuousClock.Instant,
            window: Duration,
            globalLimit: Int,
            perPeerLimit: Int,
            label: String,
            unit: String
        ) -> Bool {
            trim(now: now, window: window)

            if globalCount >= globalLimit {
                SecureLogger.warning("Global \(label) rate limit exceeded: \(globalCount)/\(globalLimit) per \(unit)", category: .security)
                return false
            }

            let peerCount = countsByPeer[peerID, default: 0]
            if peerCount >= perPeerLimit {
                SecureLogger.warning("Per-peer \(label) rate limit exceeded for \(peerID): \(peerCount)/\(perPeerLimit) per \(unit)", category: .security)
                return false
            }

            entries.append(Entry(at: now, peerID: peerID))
            countsByPeer[peerID] = peerCount + 1
            return true
        }

        mutating func reset(for peerID: PeerID) {
            guard countsByPeer.removeValue(forKey: peerID) != nil else { return }
            for index in head..<entries.count where entries[index].peerID == peerID {
                entries[index].peerID = nil
            }
        }

        mutating func removeAll() {
            entries.removeAll(keepingCapacity: false)
            head = 0
            countsByPeer.removeAll(keepingCapacity: false)
        }

        private mutating func decrementPeerCount(_ peerID: PeerID) {
            guard let count = countsByPeer[peerID] else { return }
            if count <= 1 {
                countsByPeer.removeValue(forKey: peerID)
            } else {
                countsByPeer[peerID] = count - 1
            }
        }
    }

    private struct State {
        var handshakes = SlidingWindow()
        var messages = SlidingWindow()
    }

    private let state = Mutex(State())

    /// Monotonic clock seam. Injected so window expiry and retention can be
    /// tested deterministically without threading `now` through call sites.
    private let now: () -> ContinuousClock.Instant

    init(now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.now = now
    }

    #if DEBUG
    var trackedHandshakePeerCount: Int {
        state.withLock { $0.handshakes.countsByPeer.count }
    }

    var trackedMessagePeerCount: Int {
        state.withLock { $0.messages.countsByPeer.count }
    }
    #endif

    func allowHandshake(from peerID: PeerID) -> Bool {
        state.withLock { state in
            let now = self.now()
            state.messages.trim(now: now, window: .seconds(NoiseSecurityConstants.messageRateLimitWindow))
            return state.handshakes.allow(
                peerID: peerID,
                now: now,
                window: .seconds(NoiseSecurityConstants.handshakeRateLimitWindow),
                globalLimit: NoiseSecurityConstants.maxGlobalHandshakesPerMinute,
                perPeerLimit: NoiseSecurityConstants.maxHandshakesPerMinute,
                label: "handshake",
                unit: "minute"
            )
        }
    }

    func allowMessage(from peerID: PeerID) -> Bool {
        state.withLock { state in
            let now = self.now()
            state.handshakes.trim(now: now, window: .seconds(NoiseSecurityConstants.handshakeRateLimitWindow))
            return state.messages.allow(
                peerID: peerID,
                now: now,
                window: .seconds(NoiseSecurityConstants.messageRateLimitWindow),
                globalLimit: NoiseSecurityConstants.maxGlobalMessagesPerSecond,
                perPeerLimit: NoiseSecurityConstants.maxMessagesPerSecond,
                label: "message",
                unit: "second"
            )
        }
    }

    func reset(for peerID: PeerID) {
        state.withLock { state in
            state.handshakes.reset(for: peerID)
            state.messages.reset(for: peerID)
        }
    }

    func resetAll() {
        state.withLock { state in
            state.handshakes.removeAll()
            state.messages.removeAll()
        }
    }
}
