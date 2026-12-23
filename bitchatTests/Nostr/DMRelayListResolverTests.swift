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

    @Test("A lookup that no relay could answer does not start the 10 minutes")
    func unansweredLookupIsRepeated() throws {
        let world = World()
        let contact = try NostrIdentity.generate()

        world.isLookupRelayConnected = false
        world.resolver.deliver(try makeWrap(to: contact), toRelaysListedBy: contact.publicKeyHex)
        try #require(world.lookups.first).onEOSE()

        world.resolver.deliver(try makeWrap(to: contact), toRelaysListedBy: contact.publicKeyHex)
        #expect(world.lookups.count == 2)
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
        for _ in 0...DMRelayListResolver.maxHeldWrapsPerLookup {
            world.resolver.deliver(wrap, toRelaysListedBy: contact.publicKeyHex)
        }
        let lookup = try #require(world.lookups.first)
        lookup.handler(try makeList([relayA], by: contact, at: 100))
        lookup.onEOSE()
        #expect(world.published.count == DMRelayListResolver.maxHeldWrapsPerLookup)

        let others = try (0...DMRelayListResolver.maxConcurrentLookups).map { _ in try NostrIdentity.generate() }
        for other in others {
            world.resolver.deliver(wrap, toRelaysListedBy: other.publicKeyHex)
        }
        #expect(world.lookups.count == 1 + DMRelayListResolver.maxConcurrentLookups)

        // The contact without a lookup gets one with their next message.
        world.lookups.last?.onEOSE()
        world.resolver.deliver(wrap, toRelaysListedBy: try #require(others.last).publicKeyHex)
        #expect(world.lookups.count == 2 + DMRelayListResolver.maxConcurrentLookups)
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
    var isLookupRelayConnected = true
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
            isLookupRelayConnected: { [unowned self] in isLookupRelayConnected },
            publish: { [unowned self] wrap, relays in published.append(Copy(wrap, relays)) },
            closeConnections: { [unowned self] in timesConnectionsClosed += 1 },
            isStealth: { [unowned self] in isStealth },
            now: { [unowned self] in now }
        ),
        store: store,
        notificationCenter: notificationCenter
    )
}
