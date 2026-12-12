import Foundation
import Testing
@testable import bitchat

struct BLECarrierRelayGateTests {
    static let geohash = "9q8yyk"

    static func event(geohash: String = geohash) throws -> NostrEvent {
        try NostrProtocol.createEphemeralGeohashEvent(
            content: "hello",
            geohash: geohash,
            senderIdentity: NostrIdentity.generate(),
            nickname: "tester"
        )
    }

    static func payload(
        _ event: NostrEvent,
        direction: NostrCarrierPacket.Direction = .fromGateway,
        geohash: String = geohash
    ) throws -> Data {
        let carrier = try #require(NostrCarrierPacket(direction: direction, geohash: geohash, event: event))
        return try #require(carrier.encode())
    }

    private static func bridgeEvent(kind: NostrProtocol.EventKind) throws -> NostrEvent {
        let identity = try NostrIdentity.generate()
        let event = NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: Date(),
            kind: kind,
            tags: [["r", geohash]],
            content: "hello"
        )
        return try event.sign(with: identity.schnorrSigningKey())
    }

    /// `#expect` cannot call a mutating method, so each check uses this.
    private static func accepts(_ payload: Data, date: Date = Date()) -> Bool {
        var gate = BLECarrierRelayGate()
        return gate.accepts(payload, date: date)
    }

    @Test(arguments: [NostrProtocol.EventKind.ephemeralEvent.rawValue, NostrProtocol.EventKind.geohashPresence.rawValue])
    func acceptsBridgeDownlinkKinds(kind: Int) throws {
        let event = try Self.bridgeEvent(kind: #require(NostrProtocol.EventKind(rawValue: kind)))
        let payload = try Self.payload(event, direction: .fromBridge)
        #expect(Self.accepts(payload))
    }

    @Test func acceptsFreshSignedGatewayDownlink() throws {
        let payload = try Self.payload(Self.event())
        #expect(Self.accepts(payload))
    }

    @Test(arguments: [NostrCarrierPacket.Direction.toGateway.rawValue, NostrCarrierPacket.Direction.toBridge.rawValue])
    func rejectsUplinkDirections(direction: UInt8) throws {
        let direction = try #require(NostrCarrierPacket.Direction(rawValue: direction))
        let payload = try Self.payload(Self.event(), direction: direction)
        #expect(!Self.accepts(payload))
    }

    @Test func rejectsJunkWrongCellStaleAndForged() throws {
        let event = try Self.event()
        let valid = try Self.payload(event)
        let wrongCell = try Self.payload(event, geohash: "9q8yym")
        // A gateway event has a `g` tag, not the `r` tag of a bridge event.
        let wrongTag = try Self.payload(event, direction: .fromBridge)
        var forgedEvent = event
        forgedEvent.sig = String(repeating: "0", count: 128)
        let forged = try Self.payload(forgedEvent)
        let later = Date().addingTimeInterval(GatewayService.Limits.maxEventAgeSeconds + 60)

        #expect(!Self.accepts(Data("junk".utf8)))
        #expect(!Self.accepts(wrongCell))
        #expect(!Self.accepts(wrongTag))
        #expect(!Self.accepts(valid, date: later))
        #expect(!Self.accepts(forged))
    }

    @Test func limitsSignatureChecksAndRefills() throws {
        var gate = BLECarrierRelayGate()
        var forged = try Self.event()
        forged.sig = String(repeating: "0", count: 128)
        let junk = try Self.payload(forged)
        let valid = try Self.payload(Self.event())
        let start = ContinuousClock.now

        for _ in 0..<Int(BLECarrierRelayGate.verificationsPerMinute) {
            _ = gate.accepts(junk, now: start)
        }
        let whenEmpty = gate.accepts(valid, now: start)
        let afterRefill = gate.accepts(valid, now: start.advanced(by: .seconds(1)))

        #expect(!whenEmpty)
        #expect(afterRefill)
    }

    @Test func wallClockStepDoesNotRefillSignatureChecks() throws {
        var gate = BLECarrierRelayGate()
        var forged = try Self.event()
        forged.sig = String(repeating: "0", count: 128)
        let junk = try Self.payload(forged)
        let valid = try Self.payload(Self.event())
        let start = ContinuousClock.now
        let date = Date()

        for _ in 0..<Int(BLECarrierRelayGate.verificationsPerMinute) {
            _ = gate.accepts(junk, date: date, now: start)
        }
        // The wall clock jumps 2 minutes ahead; no time passes on the budget's clock.
        let afterStep = gate.accepts(valid, date: date.addingTimeInterval(120), now: start)

        #expect(!afterStep)
    }
}
