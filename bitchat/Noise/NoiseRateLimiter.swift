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

/// Where an inbound handshake packet arrived, as the local transport saw it.
///
/// Inbound handshakes are charged to this value and never to the sender ID a
/// packet claims. That ID is unauthenticated, so a sender could rotate it to
/// use up a shared budget, or borrow a peer's to use up theirs. The link is
/// named by the local radio for the connection the bytes came in on. No
/// packet carries it, and a relay re-sends over its own connection, so a
/// sender that is not on a link is never charged as that link's peer.
enum NoiseHandshakeIngress: Hashable, Sendable {
    /// On `link`, from the peer that link is bound to.
    case linkPeer(link: String)
    /// On `link`, claiming any other sender: relayed traffic, or a link that
    /// is not bound yet.
    case relayed(link: String)
    /// With no link, such as a bridged radio or a caller without a transport.
    case unattributed
}

extension NoiseHandshakeIngress: CustomStringConvertible {
    /// For logs: the link is shortened like every other link identifier.
    var description: String {
        switch self {
        case .linkPeer(let link):
            return "link \(link.prefix(10))… (its bound peer)"
        case .relayed(let link):
            return "link \(link.prefix(10))… (relayed)"
        case .unattributed:
            return "no link"
        }
    }
}

final class NoiseRateLimiter {
    private struct SlidingWindow<Key: Hashable> {
        private struct Entry {
            let at: ContinuousClock.Instant
            var peerID: Key?
        }

        private var entries: [Entry] = []
        private var head: Int = 0
        private(set) var countsByPeer: [Key: Int] = [:]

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
            peerID: Key,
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

        mutating func reset(for peerID: Key) {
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

        private mutating func decrementPeerCount(_ peerID: Key) {
            guard let count = countsByPeer[peerID] else { return }
            if count <= 1 {
                countsByPeer.removeValue(forKey: peerID)
            } else {
                countsByPeer[peerID] = count - 1
            }
        }
    }

    private struct State {
        /// Handshakes this device starts, by target peer. Nothing an inbound
        /// packet does is charged here.
        var localHandshakes = SlidingWindow<PeerID>()
        /// Retries the session manager owns after a timeout or a rollback, by
        /// peer. Some of them follow from unauthenticated packets, so they do
        /// not draw on the total that fresh local starts share.
        var recoveryHandshakes = SlidingWindow<PeerID>()
        /// Handshakes an inbound packet starts, by where the packet arrived.
        var inboundHandshakes = SlidingWindow<NoiseHandshakeIngress>()
        var messages = SlidingWindow<PeerID>()

        /// Every call prunes all windows, so one that goes quiet does not keep
        /// its last keys.
        mutating func trimAll(now: ContinuousClock.Instant) {
            let handshakeWindow = Duration.seconds(NoiseSecurityConstants.handshakeRateLimitWindow)
            localHandshakes.trim(now: now, window: handshakeWindow)
            recoveryHandshakes.trim(now: now, window: handshakeWindow)
            inboundHandshakes.trim(now: now, window: handshakeWindow)
            messages.trim(now: now, window: .seconds(NoiseSecurityConstants.messageRateLimitWindow))
        }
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
        state.withLock { $0.localHandshakes.countsByPeer.count }
    }

    var trackedInboundHandshakeIngressCount: Int {
        state.withLock { $0.inboundHandshakes.countsByPeer.count }
    }

    var trackedMessagePeerCount: Int {
        state.withLock { $0.messages.countsByPeer.count }
    }
    #endif

    /// A handshake this device starts with `peerID`.
    func allowLocalHandshake(with peerID: PeerID) -> Bool {
        state.withLock { state in
            let now = self.now()
            state.trimAll(now: now)
            return state.localHandshakes.allow(
                peerID: peerID,
                now: now,
                window: .seconds(NoiseSecurityConstants.handshakeRateLimitWindow),
                globalLimit: NoiseSecurityConstants.maxGlobalHandshakesPerMinute,
                perPeerLimit: NoiseSecurityConstants.maxHandshakesPerMinute,
                label: "local handshake",
                unit: "minute"
            )
        }
    }

    /// The one retry the session manager owns with `peerID` after a timeout
    /// or a rollback. The manager grants at most one per attempt, so the
    /// per-peer limit is the only one that applies.
    func allowRecoveryHandshake(with peerID: PeerID) -> Bool {
        state.withLock { state in
            let now = self.now()
            state.trimAll(now: now)
            return state.recoveryHandshakes.allow(
                peerID: peerID,
                now: now,
                window: .seconds(NoiseSecurityConstants.handshakeRateLimitWindow),
                globalLimit: .max,
                perPeerLimit: NoiseSecurityConstants.maxHandshakesPerMinute,
                label: "handshake recovery",
                unit: "minute"
            )
        }
    }

    /// A handshake that a packet arriving at `ingress` starts: a responder
    /// for its initiation, or an initiation this device sends in reaction to
    /// it. Also a handshake in flight that such a packet ends because it did
    /// not authenticate. Each ingress has its own budget and there is no
    /// shared total, so packets on one link cannot use up what another link
    /// depends on. The number of links the radio keeps bounds the sum.
    func allowInboundHandshake(via ingress: NoiseHandshakeIngress) -> Bool {
        state.withLock { state in
            let now = self.now()
            state.trimAll(now: now)
            return state.inboundHandshakes.allow(
                peerID: ingress,
                now: now,
                window: .seconds(NoiseSecurityConstants.handshakeRateLimitWindow),
                globalLimit: .max,
                perPeerLimit: NoiseSecurityConstants.maxHandshakesPerMinute,
                label: "inbound handshake",
                unit: "minute"
            )
        }
    }

    func allowMessage(from peerID: PeerID) -> Bool {
        state.withLock { state in
            let now = self.now()
            state.trimAll(now: now)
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
            state.localHandshakes.reset(for: peerID)
            state.recoveryHandshakes.reset(for: peerID)
            state.messages.reset(for: peerID)
        }
    }

    func resetAll() {
        state.withLock { state in
            state.localHandshakes.removeAll()
            state.recoveryHandshakes.removeAll()
            state.inboundHandshakes.removeAll()
            state.messages.removeAll()
        }
    }
}
