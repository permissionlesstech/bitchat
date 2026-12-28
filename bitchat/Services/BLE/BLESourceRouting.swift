import BitFoundation
import Foundation

// MARK: - Source-Route Origination

/// Decides whether an outbound directed packet should carry a v2 source route.
enum BLESourceRouteOriginationPolicy {
    static func route(
        for packet: BitchatPacket,
        to recipient: PeerID,
        localPeerIDData: Data,
        isRecipientConnected: (PeerID) -> Bool,
        shouldAttemptRoute: (PeerID) -> Bool,
        computeRoute: (PeerID) -> [Data]?
    ) -> [Data]? {
        guard packet.route == nil,
              packet.type != MessageType.fragment.rawValue else { return nil }
        guard packet.senderID == localPeerIDData else { return nil }
        guard let recipientData = packet.recipientID,
              recipientData.count == 8,
              !recipientData.allSatisfy({ $0 == 0xFF }) else { return nil }
        guard packet.ttl > 1 else { return nil }
        guard !isRecipientConnected(recipient) else { return nil }
        guard shouldAttemptRoute(recipient) else { return nil }
        guard let route = computeRoute(recipient), !route.isEmpty else { return nil }
        return route
    }
}

// MARK: - Source-Route Failure Suppression

/// What shows that a routed packet reached its recipient. Each needs the
/// recipient's Noise keys, so only the recipient can produce it; a packet
/// that merely carries the recipient's ID in its sender field shows nothing.
enum BLESourceRouteConfirmation: Hashable {
    /// A delivery or read receipt that names this private message.
    case receipt(messageID: String)
    /// The recipient's handshake message that completes the Noise handshake
    /// on this side.
    case handshake
    /// A packet from the recipient that decrypts under the Noise session.
    /// The side that starts a handshake also writes its last message, and
    /// holds a session before the recipient has read it. Only what the
    /// recipient then sends under that session shows that it did.
    case sessionTraffic
}

/// Tracks whether source-routed sends to a recipient appear to be working,
/// falling back to flooding when a routed send goes unconfirmed.
struct BLESourceRouteFailureCache {
    struct Config {
        var confirmationWindowSeconds: TimeInterval = TransportConfig.bleSourceRouteConfirmationWindowSeconds
        var suppressionSeconds: TimeInterval = TransportConfig.bleSourceRouteSuppressionSeconds
    }

    /// Unconfirmed routed sends tracked per recipient. The oldest ones set
    /// the deadline, so sends beyond the cap need no entry of their own.
    static let maxAwaitedPerRecipient = 32

    private struct State {
        var awaiting: [BLESourceRouteConfirmation: ContinuousClock.Instant] = [:]
        var suppressedUntil: ContinuousClock.Instant?
    }

    private let config: Config
    /// Monotonic clock seam for calls that name no instant. Injected so the
    /// engine's waits can be tested deterministically.
    private let clock: () -> ContinuousClock.Instant
    private var states: [PeerID: State] = [:]

    init(config: Config = Config(), clock: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.config = config
        self.clock = clock
    }

    mutating func shouldAttemptRoute(to recipient: PeerID, now: ContinuousClock.Instant? = nil) -> Bool {
        let now = now ?? clock()
        guard var state = states[recipient] else { return true }

        if let until = state.suppressedUntil {
            guard now >= until else { return false }
            state.suppressedUntil = nil
        }

        let window = Duration.seconds(config.confirmationWindowSeconds)
        if state.awaiting.values.contains(where: { $0.duration(to: now) > window }) {
            state.awaiting.removeAll()
            state.suppressedUntil = now.advanced(by: .seconds(config.suppressionSeconds))
            states[recipient] = state
            return false
        }

        states[recipient] = state
        return true
    }

    /// Records a routed send that the recipient is expected to answer with
    /// `confirmation`. A repeat of a send that is still unconfirmed keeps
    /// its first deadline.
    mutating func noteRoutedSend(
        to recipient: PeerID,
        awaiting confirmation: BLESourceRouteConfirmation,
        now: ContinuousClock.Instant? = nil
    ) {
        var state = states[recipient] ?? State()
        guard state.awaiting[confirmation] == nil,
              state.awaiting.count < Self.maxAwaitedPerRecipient else { return }
        state.awaiting[confirmation] = now ?? clock()
        states[recipient] = state
    }

    /// Ends the wait for one routed send: the recipient confirmed it, or the
    /// outbox retired the message (it was acknowledged over another
    /// transport, deleted or expired).
    mutating func stopAwaiting(_ confirmation: BLESourceRouteConfirmation, from peer: PeerID) {
        guard var state = states[peer],
              state.awaiting.removeValue(forKey: confirmation) != nil else { return }
        if state.awaiting.isEmpty, state.suppressedUntil == nil {
            states.removeValue(forKey: peer)
        } else {
            states[peer] = state
        }
    }

    mutating func prune(now: ContinuousClock.Instant? = nil) {
        let now = now ?? clock()
        let awaitingRetention = Duration.seconds(config.confirmationWindowSeconds + config.suppressionSeconds)
        states = states.compactMapValues { state in
            var state = state
            if let until = state.suppressedUntil, now >= until {
                state.suppressedUntil = nil
            }
            state.awaiting = state.awaiting.filter { $0.value.duration(to: now) <= awaitingRetention }
            return state.awaiting.isEmpty && state.suppressedUntil == nil ? nil : state
        }
    }
}

// MARK: - Source-Route Forwarding

struct BLERouteForwardingPlan {
    let shouldSuppressFloodRelay: Bool
    let forwardPacket: BitchatPacket?
    let nextHop: PeerID?

    static let allowFloodRelay = BLERouteForwardingPlan(
        shouldSuppressFloodRelay: false,
        forwardPacket: nil,
        nextHop: nil
    )

    static let suppressFloodRelay = BLERouteForwardingPlan(
        shouldSuppressFloodRelay: true,
        forwardPacket: nil,
        nextHop: nil
    )

    static func forward(_ packet: BitchatPacket, to nextHop: PeerID) -> BLERouteForwardingPlan {
        BLERouteForwardingPlan(
            shouldSuppressFloodRelay: true,
            forwardPacket: packet,
            nextHop: nextHop
        )
    }
}

struct BLERouteForwardingPolicy {
    static func plan(
        for packet: BitchatPacket,
        localPeerID: PeerID,
        localRoutingData: Data?,
        routingPeer: (Data) -> PeerID?,
        isPeerConnected: (PeerID) -> Bool
    ) -> BLERouteForwardingPlan {
        if packet.type == MessageType.requestSync.rawValue {
            return .suppressFloodRelay
        }

        if PeerID(hexData: packet.recipientID) == localPeerID {
            return .suppressFloodRelay
        }

        guard let route = packet.route, !route.isEmpty else {
            return .allowFloodRelay
        }

        guard packet.ttl > 1 else {
            return .suppressFloodRelay
        }

        guard let localRoutingData else {
            return .allowFloodRelay
        }

        guard let localIndex = route.firstIndex(of: localRoutingData) else {
            guard packet.senderID == localRoutingData else {
                return .allowFloodRelay
            }
            return forward(packet, toRouteData: route[0], routingPeer: routingPeer, isPeerConnected: isPeerConnected)
        }

        if localIndex == route.count - 1 {
            guard let destinationPeer = PeerID(hexData: packet.recipientID),
                  isPeerConnected(destinationPeer) else {
                return .allowFloodRelay
            }
            return .forward(relayed(packet), to: destinationPeer)
        }

        return forward(
            packet,
            toRouteData: route[localIndex + 1],
            routingPeer: routingPeer,
            isPeerConnected: isPeerConnected
        )
    }

    private static func forward(
        _ packet: BitchatPacket,
        toRouteData routeData: Data,
        routingPeer: (Data) -> PeerID?,
        isPeerConnected: (PeerID) -> Bool
    ) -> BLERouteForwardingPlan {
        guard let nextPeer = routingPeer(routeData),
              isPeerConnected(nextPeer) else {
            return .allowFloodRelay
        }

        return .forward(relayed(packet), to: nextPeer)
    }

    private static func relayed(_ packet: BitchatPacket) -> BitchatPacket {
        var relayPacket = packet
        relayPacket.ttl = packet.ttl - 1
        return relayPacket
    }
}
