//
// DMRelayListResolverTests.swift
// bitchatTests
//
// The copy of an account DM for the relays on its recipient's own list: which
// lists count, when a lookup runs, and what a panic wipe leaves behind. How a
// copy travels is covered in `GiftWrapSendCircuitTests`.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Testing
@testable import bitchat

@Suite("Copies of account DMs for the relays a contact lists")
@MainActor
struct DMRelayListResolverTests {
    private let relayA = "wss://inbox-a.example.com"
    private let relayB = "wss://inbox-b.example.com"

    @Test("The first message waits for the lookup, the next one uses its result")
    func firstMessageWaitsForLookup() throws {
        let world = World()
        let contact = try NostrIdentity.generate()
        let first = try makeWrap(to: contact)
        let second = try makeWrap(to: contact)

        world.resolver.deliver(first, toRelaysListedBy: contact.publicKeyHex.uppercased())

        let lookup = try #require(world.lookups.first)
        #expect(lookup.filter.kinds == [NostrProtocol.EventKind.dmRelayList.rawValue])
        #expect(lookup.filter.authors == [contact.publicKeyHex])
        #expect(world.published.isEmpty)

        lookup.handler(try makeList([relayA, relayB], by: contact, at: 100))
        #expect(world.published.isEmpty)
        lookup.onEOSE()
        #expect(world.published == [Copy(first, [relayA, relayB])])
        #expect(world.unsubscribed == [lookup.id])

        world.resolver.deliver(second, toRelaysListedBy: contact.publicKeyHex)
        #expect(world.published == [Copy(first, [relayA, relayB]), Copy(second, [relayA, relayB])])
        #expect(world.lookups.count == 1)
    }

    @Test("A contact is looked up at most once in 10 minutes, also when they have no list")
    func lookupCooldown() throws {
        let world = World()
        let contact = try NostrIdentity.generate()
        let start = world.now

        world.resolver.deliver(try makeWrap(to: contact), toRelaysListedBy: contact.publicKeyHex)
        try #require(world.lookups.first).onEOSE()

        world.now = start.addingTimeInterval(DMRelayListResolver.lookupCooldownSeconds)
        world.resolver.deliver(try makeWrap(to: contact), toRelaysListedBy: contact.publicKeyHex)
        #expect(world.lookups.count == 1)

        world.now = start.addingTimeInterval(DMRelayListResolver.lookupCooldownSeconds + 1)
        let later = try makeWrap(to: contact)
        world.resolver.deliver(later, toRelaysListedBy: contact.publicKeyHex)
        try #require(world.lookups.count == 2)
        world.lookups[1].handler(try makeList([relayA], by: contact, at: 100))
        world.lookups[1].onEOSE()

        #expect(world.published == [Copy(later, [relayA])])
    }

    @Test("A message whose lookup no relay could answer leaves with the lookup of the next message")
    func unansweredLookupIsRepeated() throws {
        let world = World()
        let contact = try NostrIdentity.generate()
        let first = try makeWrap(to: contact)
        let second = try makeWrap(to: contact)

        world.lookupReach = .noRelay
        world.resolver.deliver(first, toRelaysListedBy: contact.publicKeyHex)
        try #require(world.lookups.first).onEOSE()
        #expect(world.published.isEmpty)

        world.resolver.deliver(second, toRelaysListedBy: contact.publicKeyHex)
        try #require(world.lookups.count == 2)
        world.lookups[1].handler(try makeList([relayA], by: contact, at: 100))
        world.lookups[1].onEOSE()

        #expect(world.published == [Copy(first, [relayA]), Copy(second, [relayA])])
    }

    @Test("When a relay is missing from a lookup without a list, the next lookup runs after 1 minute")
    func incompleteLookupIsRepeatedAfterAPause() throws {
        let world = World()
        let contact = try NostrIdentity.generate()
        let start = world.now
        let wraps = try (0..<3).map { _ in try makeWrap(to: contact) }

        world.lookupReach = .someRelays
        world.resolver.deliver(wraps[0], toRelaysListedBy: contact.publicKeyHex)
        try #require(world.lookups.first).onEOSE()

        world.now = start.addingTimeInterval(DMRelayListResolver.incompleteLookupCooldownSeconds)
        world.resolver.deliver(wraps[1], toRelaysListedBy: contact.publicKeyHex)
        #expect(world.lookups.count == 1)
        #expect(world.published.isEmpty)

        world.now = start.addingTimeInterval(DMRelayListResolver.incompleteLookupCooldownSeconds + 1)
        world.resolver.deliver(wraps[2], toRelaysListedBy: contact.publicKeyHex)
        try #require(world.lookups.count == 2)
        world.lookups[1].handler(try makeList([relayA], by: contact, at: 100))
        world.lookups[1].onEOSE()
        #expect(world.published == wraps.map { Copy($0, [relayA]) })

        // A found list counts for 10 minutes, also when a relay was missing.
        world.now = world.now.addingTimeInterval(DMRelayListResolver.lookupCooldownSeconds)
        world.resolver.deliver(wraps[0], toRelaysListedBy: contact.publicKeyHex)
        #expect(world.lookups.count == 2)
    }

    @Test("Messages go to the list we know when a later lookup is incomplete", arguments: [
        DMRelayListResolver.LookupReach.someRelays, .noRelay
    ])
    func incompleteLookupUsesTheKnownList(reach: DMRelayListResolver.LookupReach) throws {
        let world = World()
        let contact = try NostrIdentity.generate()
        let wrap = try makeWrap(to: contact)
        world.store.recordDMRelays([relayA], createdAt: 100, forPubkeyHex: contact.publicKeyHex)

        world.lookupReach = reach
        world.resolver.deliver(wrap, toRelaysListedBy: contact.publicKeyHex)
        try #require(world.lookups.first).onEOSE()

        #expect(world.published == [Copy(wrap, [relayA])])
    }

    @Test("A message without a complete lookup waits 10 minutes at most, and only for its own contact")
    func waitingMessagesExpire() throws {
        let world = World()
        let contact = try NostrIdentity.generate()
        let other = try NostrIdentity.generate()
        let start = world.now
        let wraps = try (0..<3).map { _ in try makeWrap(to: contact) }
        world.lookupReach = .noRelay
        world.resolver.deliver(wraps[0], toRelaysListedBy: contact.publicKeyHex)
        try #require(world.lookups.last).onEOSE()
        world.now = start.addingTimeInterval(1)
        world.resolver.deliver(try makeWrap(to: other), toRelaysListedBy: other.publicKeyHex)
        try #require(world.lookups.last).onEOSE()
        // The second try keeps the time of the first message.
        world.resolver.deliver(wraps[1], toRelaysListedBy: contact.publicKeyHex)
        try #require(world.lookups.last).onEOSE()

        world.now = start.addingTimeInterval(DMRelayListResolver.heldWrapLifetimeSeconds)
        world.resolver.deliver(wraps[2], toRelaysListedBy: contact.publicKeyHex)
        let lookup = try #require(world.lookups.last)
        lookup.handler(try makeList([relayA], by: contact, at: 100))
        lookup.onEOSE()

        #expect(world.published == [Copy(wraps[1], [relayA]), Copy(wraps[2], [relayA])])
    }

    enum Wipe {
        case stealthMode
        case panic
    }

    @Test("Stealth Mode and a panic wipe drop a message that waits for the next lookup", arguments: [
        Wipe.stealthMode, .panic
    ])
    func wipeDropsWaitingMessages(wipe: Wipe) throws {
        let world = World()
        let contact = try NostrIdentity.generate()
        world.lookupReach = .noRelay
        world.resolver.deliver(try makeWrap(to: contact), toRelaysListedBy: contact.publicKeyHex)
        try #require(world.lookups.first).onEOSE()

        switch wipe {
        case .stealthMode:
            world.isStealth = true
            world.notificationCenter.post(name: PrivacyModeSettings.didChangeNotification, object: nil)
            world.isStealth = false
        case .panic:
            world.resolver.resetForPanic()
        }

        let later = try makeWrap(to: contact)
        world.resolver.deliver(later, toRelaysListedBy: contact.publicKeyHex)
        let lookup = try #require(world.lookups.last)
        lookup.handler(try makeList([relayA], by: contact, at: 100))
        lookup.onEOSE()
        #expect(world.published == [Copy(later, [relayA])])
    }

    @Test("Only a list that the contact signed counts")
    func forgedListsAreIgnored() throws {
        let world = World()
        let contact = try NostrIdentity.generate()
        let stranger = try NostrIdentity.generate()

        world.resolver.deliver(try makeWrap(to: contact), toRelaysListedBy: contact.publicKeyHex)
        let lookup = try #require(world.lookups.first)

        // The stranger's own list, their list under the contact's name, and
        // another kind of event that the contact signed.
        lookup.handler(try makeList([relayA], by: stranger, at: 100))
        lookup.handler(try makeList([relayA], by: contact, signer: stranger, at: 100))
        lookup.handler(try makeList([relayA], by: contact, at: 100, kind: .textNote))
        lookup.onEOSE()

        #expect(world.published.isEmpty)
        #expect(world.store.dmRelays(forPubkeyHex: contact.publicKeyHex).isEmpty)
        #expect(world.store.dmRelays(forPubkeyHex: stranger.publicKeyHex).isEmpty)
    }

    @Test("The newest list wins in any order of arrival, also when it is empty", arguments: [true, false])
    func newestListWins(newestIsEmpty: Bool) throws {
        let world = World()
        let contact = try NostrIdentity.generate()
        let wrap = try makeWrap(to: contact)
        let newest = newestIsEmpty ? [] : [relayB]

        world.resolver.deliver(wrap, toRelaysListedBy: contact.publicKeyHex)
        let lookup = try #require(world.lookups.first)
        lookup.handler(try makeList([relayA], by: contact, at: 100))
        lookup.handler(try makeList(newest, by: contact, at: 300))
        lookup.handler(try makeList([relayA], by: contact, at: 200))
        lookup.onEOSE()

        #expect(world.published == (newestIsEmpty ? [] : [Copy(wrap, [relayB])]))
    }

    @Test("Stealth Mode looks up nothing and sends no copy, also with a known list")
    func stealthModeSendsNothing() throws {
        let world = World()
        let contact = try NostrIdentity.generate()
        world.store.recordDMRelays([relayA], createdAt: 100, forPubkeyHex: contact.publicKeyHex)

        world.isStealth = true
        world.resolver.deliver(try makeWrap(to: contact), toRelaysListedBy: contact.publicKeyHex)
        #expect(world.lookups.isEmpty)

        // Switched on while a lookup runs.
        world.isStealth = false
        world.resolver.deliver(try makeWrap(to: contact), toRelaysListedBy: contact.publicKeyHex)
        world.isStealth = true
        try #require(world.lookups.first).onEOSE()

        #expect(world.published.isEmpty)
    }

    @Test("Stealth Mode closes a running lookup and the relay connections, Everyday Mode keeps them")
    func stealthModeClosesARunningLookup() throws {
        let world = World()
        let contact = try NostrIdentity.generate()
        world.resolver.deliver(try makeWrap(to: contact), toRelaysListedBy: contact.publicKeyHex)
        let lookup = try #require(world.lookups.first)

        world.notificationCenter.post(name: PrivacyModeSettings.didChangeNotification, object: nil)
        #expect(world.unsubscribed.isEmpty)
        #expect(world.timesConnectionsClosed == 0)

        world.isStealth = true
        world.notificationCenter.post(name: PrivacyModeSettings.didChangeNotification, object: nil)
        #expect(world.unsubscribed == [lookup.id])
        #expect(world.timesConnectionsClosed == 1)

        // The waiting message does not come back with Everyday Mode.
        world.isStealth = false
        lookup.handler(try makeList([relayA], by: contact, at: 100))
        lookup.onEOSE()
        #expect(world.published.isEmpty)
    }

    @Test("A panic wipe during a lookup drops the waiting messages and closes the lookup")
    func panicWipeDuringLookup() throws {
        let world = World()
        let contact = try NostrIdentity.generate()

        world.resolver.deliver(try makeWrap(to: contact), toRelaysListedBy: contact.publicKeyHex)
        let lookup = try #require(world.lookups.first)
        world.resolver.wipeForPanic()
        #expect(world.unsubscribed == [lookup.id])

        // The relay answers after the wipe.
        lookup.handler(try makeList([relayA], by: contact, at: 100))
        lookup.onEOSE()
        #expect(world.published.isEmpty)
        #expect(world.store.dmRelays(forPubkeyHex: contact.publicKeyHex).isEmpty)

        // Whom we wrote to before the wipe leaves no trace in the next lookup.
        world.resolver.deliver(try makeWrap(to: contact), toRelaysListedBy: contact.publicKeyHex)
        #expect(world.lookups.count == 2)
    }

    @Test("A lookup that ends inside the subscribe call still sends the message")
    func lookupEndsSynchronously() throws {
        let world = World()
        let contact = try NostrIdentity.generate()
        world.store.recordDMRelays([relayA], createdAt: 100, forPubkeyHex: contact.publicKeyHex)
        let wrap = try makeWrap(to: contact)

        world.endsLookupsAtOnce = true
        world.resolver.deliver(wrap, toRelaysListedBy: contact.publicKeyHex)

        #expect(world.published == [Copy(wrap, [relayA])])
    }

    @Test("Messages that wait and lookups that run are limited")
    func limits() throws {
        let world = World()
        let contact = try NostrIdentity.generate()
        let wrap = try makeWrap(to: contact)
        for _ in 0...DMRelayListResolver.maxHeldWraps {
            world.resolver.deliver(wrap, toRelaysListedBy: contact.publicKeyHex)
        }
        let lookup = try #require(world.lookups.first)
        lookup.handler(try makeList([relayA], by: contact, at: 100))
        lookup.onEOSE()
        #expect(world.published.count == DMRelayListResolver.maxHeldWraps)

        let others = try (0...DMRelayListResolver.maxConcurrentLookups).map { _ in try NostrIdentity.generate() }
        for other in others {
            world.resolver.deliver(wrap, toRelaysListedBy: other.publicKeyHex)
        }
        #expect(world.lookups.count == 1 + DMRelayListResolver.maxConcurrentLookups)

        // The contact without a lookup gets one with their next message, and
        // the first message leaves with it.
        world.lookups.last?.onEOSE()
        let last = try #require(others.last)
        world.resolver.deliver(wrap, toRelaysListedBy: last.publicKeyHex)
        try #require(world.lookups.count == 2 + DMRelayListResolver.maxConcurrentLookups)
        let publishedBefore = world.published.count
        world.lookups.last?.handler(try makeList([relayB], by: last, at: 100))
        world.lookups.last?.onEOSE()
        #expect(world.published.dropFirst(publishedBefore) == [Copy(wrap, [relayB]), Copy(wrap, [relayB])])
    }

    @Test("The oldest messages make room when too many wait for a next lookup")
    func waitingMessagesAreLimited() throws {
        let world = World()
        let contact = try NostrIdentity.generate()
        world.lookupReach = .someRelays
        let wraps = try (0..<(DMRelayListResolver.maxHeldWraps + 2)).map { _ in try makeWrap(to: contact) }
        world.resolver.deliver(wraps[0], toRelaysListedBy: contact.publicKeyHex)
        try #require(world.lookups.first).onEOSE()
        for wrap in wraps.dropFirst().dropLast() {
            world.resolver.deliver(wrap, toRelaysListedBy: contact.publicKeyHex)
        }

        world.now = world.now.addingTimeInterval(DMRelayListResolver.incompleteLookupCooldownSeconds + 1)
        world.resolver.deliver(try #require(wraps.last), toRelaysListedBy: contact.publicKeyHex)
        try #require(world.lookups.count == 2)
        world.lookups[1].handler(try makeList([relayA], by: contact, at: 100))
        world.lookups[1].onEOSE()

        #expect(world.published == wraps.suffix(DMRelayListResolver.maxHeldWraps).map { Copy($0, [relayA]) })
    }

    // MARK: - Helpers

    private func makeWrap(to contact: NostrIdentity) throws -> NostrEvent {
        try NostrProtocol.createPrivateMessage(
            content: "hello",
            recipientPubkey: contact.publicKeyHex,
            senderIdentity: try NostrIdentity.generate()
        )
    }

    private func makeList(
        _ relays: [String],
        by author: NostrIdentity,
        signer: NostrIdentity? = nil,
        at createdAt: Int,
        kind: NostrProtocol.EventKind = .dmRelayList
    ) throws -> NostrEvent {
        try NostrEvent(
            pubkey: author.publicKeyHex,
            createdAt: Date(timeIntervalSince1970: TimeInterval(createdAt)),
            kind: kind,
            tags: relays.map { ["relay", $0] },
            content: ""
        ).sign(with: (signer ?? author).schnorrSigningKey())
    }
}

/// One copy handed to the relay manager.
private struct Copy: Equatable {
    // periphery:ignore - read only via the synthesized Equatable
    let wrapID: String
    // periphery:ignore - read only via the synthesized Equatable
    let relays: [String]

    init(_ wrap: NostrEvent, _ relays: [String]) {
        self.wrapID = wrap.id
        self.relays = relays
    }
}

/// A resolver whose relays are played by the test.
@MainActor
private final class World {
    struct Lookup {
        let filter: NostrFilter
        let id: String
        let handler: (NostrEvent) -> Void
        let onEOSE: () -> Void
    }

    let store = NostrPeerInteropStore()
    private(set) var lookups: [Lookup] = []
    private(set) var unsubscribed: [String] = []
    private(set) var published: [Copy] = []
    private(set) var timesConnectionsClosed = 0
    let notificationCenter = NotificationCenter()
    var lookupReach = DMRelayListResolver.LookupReach.everyRelay
    var isStealth = false
    var endsLookupsAtOnce = false
    var now = Date(timeIntervalSince1970: 1_700_000_000)

    private(set) lazy var resolver = DMRelayListResolver(
        dependencies: DMRelayListResolver.Dependencies(
            subscribe: { [unowned self] filter, id, handler, onEOSE in
                lookups.append(Lookup(filter: filter, id: id, handler: handler, onEOSE: onEOSE))
                if endsLookupsAtOnce { onEOSE() }
            },
            unsubscribe: { [unowned self] id in
                unsubscribed.append(id)
                // As the relay manager does when a subscription closes.
                lookups.first { $0.id == id }?.onEOSE()
            },
            lookupReach: { [unowned self] in lookupReach },
            publish: { [unowned self] wrap, relays in published.append(Copy(wrap, relays)) },
            closeConnections: { [unowned self] in timesConnectionsClosed += 1 },
            isStealth: { [unowned self] in isStealth },
            now: { [unowned self] in now }
        ),
        store: store,
        notificationCenter: notificationCenter
    )
}
