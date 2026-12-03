import Foundation

/// Decides whether a received broadcast `nostrCarrier` may be delivered and
/// relayed. The packet is unsigned and gets full fanout, so only a fresh,
/// well-formed downlink with a valid event signature may pass.
struct BLECarrierRelayGate {
    /// Caps signature checks, so junk cannot occupy the engine queue.
    static let verificationsPerMinute = 720.0

    private var tokens = BLECarrierRelayGate.verificationsPerMinute
    private var lastRefillAt: Date?

    mutating func accepts(_ payload: Data, now: Date = Date()) -> Bool {
        guard let carrier = NostrCarrierPacket.decode(payload),
              Geohash.isValidGeohash(carrier.geohash),
              let event = carrier.event(),
              Self.matches(event, carrier: carrier),
              abs(now.timeIntervalSince1970 - TimeInterval(event.created_at))
                <= GatewayService.Limits.maxEventAgeSeconds,
              takeToken(now: now) else {
            return false
        }
        return event.isValidSignature()
    }

    /// The kind and cell tag that `GatewayService` and `BridgeService` accept
    /// for each downlink direction. Uplinks are never broadcast.
    private static func matches(_ event: NostrEvent, carrier: NostrCarrierPacket) -> Bool {
        let cellTag: String
        let kinds: Set<Int>
        switch carrier.direction {
        case .fromGateway:
            cellTag = "g"
            kinds = GatewayService.supportedCarriedKinds
        case .fromBridge:
            cellTag = "r"
            kinds = [
                NostrProtocol.EventKind.ephemeralEvent.rawValue,
                NostrProtocol.EventKind.geohashPresence.rawValue
            ]
        case .toGateway, .toBridge:
            return false
        }
        return kinds.contains(event.kind)
            && event.tags.contains { $0.count >= 2 && $0[0] == cellTag && $0[1] == carrier.geohash }
    }

    private mutating func takeToken(now: Date) -> Bool {
        if let lastRefillAt {
            let refill = max(0, now.timeIntervalSince(lastRefillAt)) * Self.verificationsPerMinute / 60
            tokens = min(Self.verificationsPerMinute, tokens + refill)
        }
        lastRefillAt = now
        guard tokens >= 1 else { return false }
        tokens -= 1
        return true
    }
}
