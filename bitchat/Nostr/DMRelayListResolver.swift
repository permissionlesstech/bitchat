//
// DMRelayListResolver.swift
// bitchat
//
// Sends a copy of an account DM to the relays that its recipient reads.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Combine
import Foundation
import Tor

/// A NIP-17 client names the relays of its inbox in a signed kind-10050 list.
/// Two app versions can have different default relays, and a contact can use
/// another Nostr app. A DM on our default relays alone then never arrives.
///
/// The resolver looks up the contact's list on the default relays and sends
/// the same gift wrap to the relays on it. The caller sends to the default
/// relays itself and hands over a wrap only after that: a copy never decides
/// whether a message counts as sent. A listed relay can accept a wrap and
/// still hide it from the recipient.
///
/// Lists and lookups stay in memory.
@MainActor
final class DMRelayListResolver {
    struct Dependencies {
        var subscribe: @MainActor (
            _ filter: NostrFilter,
            _ id: String,
            _ handler: @escaping (NostrEvent) -> Void,
            _ onEOSE: @escaping () -> Void
        ) -> Void
        var unsubscribe: @MainActor (_ id: String) -> Void
        /// How many of the relays could answer the lookup that ends. EOSE also
        /// fires when a relay was not reachable, and that must not count as
        /// "this contact has no list".
        var lookupReach: @MainActor () -> LookupReach
        var publish: @MainActor (_ wrap: NostrEvent, _ relayURLs: [String]) -> Void
        /// Closes the connections for lookups and copies. Requests and copies
        /// that wait for one of them are dropped.
        var closeConnections: @MainActor () -> Void
        var isStealth: @MainActor () -> Bool
        var now: () -> Date

        static func live(
            manager: @escaping @MainActor () -> NostrRelayManager = { .shared }
        ) -> Dependencies {
            Dependencies(
                subscribe: { filter, id, handler, onEOSE in
                    manager().subscribe(
                        filter: filter,
                        id: id,
                        isolationContext: .dmRelayListLookup,
                        awaitsEveryRelay: true,
                        handler: handler,
                        onEOSE: onEOSE
                    )
                },
                unsubscribe: { manager().endLookup(id: $0) },
                lookupReach: {
                    let relays = manager().allowedRelayList(from: manager().defaultRelays)
                    let connected = relays.filter {
                        manager().isAnyRelayConnected(among: [$0], isolationContext: .dmRelayListLookup)
                    }
                    if connected.isEmpty { return .noRelay }
                    return connected.count == relays.count ? .everyRelay : .someRelays
                },
                publish: { manager().sendGiftWrap($0, toContactListedRelays: $1) },
                closeConnections: {
                    manager().disconnectIsolationContext(.dmRelayListLookup)
                    manager().disconnectIsolationContext(.contactListedGiftWrapSend)
                },
                isStealth: { PrivacyModeSettings.mode == .stealth },
                now: Date.init
            )
        }
    }

    enum LookupReach {
        case everyRelay
        case someRelays
        case noRelay
    }

    private struct HeldWrap {
        let wrap: NostrEvent
        let recipient: String
        let since: Date
    }

    private struct Lookup {
        let id: String
        var heldWraps: [HeldWrap]
        var foundList = false
    }

    static let shared = DMRelayListResolver()

    static let lookupCooldownSeconds: TimeInterval = 10 * 60
    /// Pause after a lookup that found no list while a relay could not be
    /// reached. A default relay can be down for hours, so without a pause each
    /// message to a contact without a list would start a lookup.
    static let incompleteLookupCooldownSeconds: TimeInterval = 60
    static let maxConcurrentLookups = 8
    /// Limit for one lookup, and for all contacts between two lookups.
    static let maxHeldWraps = 64
    static let heldWrapLifetimeSeconds: TimeInterval = 10 * 60

    private let dependencies: Dependencies
    private let store: NostrPeerInteropStore
    private var lookups: [String: Lookup] = [:]
    /// Contacts whose list was found, or who have none on any relay.
    private var answeredLookups = BoundedCache<String, Void>(capacity: 1024, ttl: lookupCooldownSeconds)
    private var incompleteLookups = BoundedCache<String, Void>(capacity: 1024, ttl: incompleteLookupCooldownSeconds)
    /// Wraps for contacts whose list no lookup could find or rule out yet.
    /// They leave with the contact's next lookup.
    private var waitingWraps: [HeldWrap] = []
    private var privacyModeChanges: AnyCancellable?

    init(
        dependencies: Dependencies = .live(),
        store: NostrPeerInteropStore = .shared,
        notificationCenter: NotificationCenter = .default
    ) {
        self.dependencies = dependencies
        self.store = store
        privacyModeChanges = Self.observePrivacyMode(center: notificationCenter, resolver: self)
    }

    private nonisolated static func observePrivacyMode(
        center: NotificationCenter,
        resolver: DMRelayListResolver
    ) -> AnyCancellable {
        center
            .publisher(for: PrivacyModeSettings.didChangeNotification)
            .sink { [weak resolver] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        resolver?.stopInStealthMode()
                    }
                } else {
                    Task { @MainActor [weak resolver] in
                        resolver?.stopInStealthMode()
                    }
                }
            }
    }

    /// Sends `wrap` to the relays that `recipientHex` lists. When a lookup is
    /// due, the wrap waits for its result, so it goes to the newest list.
    func deliver(_ wrap: NostrEvent, toRelaysListedBy recipientHex: String) {
        guard !dependencies.isStealth(),
              let recipient = NostrProtocol.normalizePubkeyHex(recipientHex) else {
            return
        }
        let now = dependencies.now()
        let held = HeldWrap(wrap: wrap, recipient: recipient, since: now)
        if let running = lookups[recipient] {
            if running.heldWraps.count < Self.maxHeldWraps {
                lookups[recipient]?.heldWraps.append(held)
            }
            return
        }
        let isAnswered = answeredLookups.contains(recipient, now: now)
        guard !isAnswered,
              !incompleteLookups.contains(recipient, now: now),
              lookups.count < Self.maxConcurrentLookups else {
            send([held], to: recipient, isAnswered: isAnswered)
            return
        }
        startLookup(for: recipient, holding: takeWaitingWraps(for: recipient) + [held])
    }

    /// Forgets every lookup and held wrap. The lists are in `store`, which has
    /// its own reset.
    func resetForPanic() {
        dropLookups()
    }

    /// A lookup or a copy can still wait for its connection when Stealth Mode
    /// starts. Both name the contact to a relay, so neither may go out later.
    private func stopInStealthMode() {
        guard dependencies.isStealth() else { return }
        dropLookups()
        dependencies.closeConnections()
    }

    private func dropLookups() {
        let ids = lookups.values.map(\.id)
        lookups.removeAll()
        answeredLookups.removeAll()
        incompleteLookups.removeAll()
        waitingWraps.removeAll()
        ids.forEach(dependencies.unsubscribe)
    }

    private func startLookup(for recipient: String, holding heldWraps: [HeldWrap]) {
        let id = "dm-relays-\(UUID().uuidString.prefix(8))"
        // Registered first: `subscribe` can report EOSE before it returns.
        lookups[recipient] = Lookup(id: id, heldWraps: Array(heldWraps.suffix(Self.maxHeldWraps)))
        dependencies.subscribe(
            .dmRelayList(of: recipient),
            id,
            { [weak self] event in self?.receive(event, lookupID: id, recipient: recipient) },
            { [weak self] in self?.finishLookup(id: id, recipient: recipient) }
        )
    }

    private func receive(_ event: NostrEvent, lookupID: String, recipient: String) {
        guard lookups[recipient]?.id == lookupID,
              event.pubkey.lowercased() == recipient,
              let relays = NostrProtocol.parseDMRelayList(from: event) else {
            return
        }
        lookups[recipient]?.foundList = true
        store.recordDMRelays(relays, createdAt: event.created_at, forPubkeyHex: recipient)
    }

    private func finishLookup(id: String, recipient: String) {
        // Closing the subscription reports EOSE again: act on the first one.
        guard lookups[recipient]?.id == id,
              let lookup = lookups.removeValue(forKey: recipient) else {
            return
        }
        let reach = dependencies.lookupReach()
        let isAnswered = lookup.foundList || reach == .everyRelay
        if isAnswered {
            answeredLookups.set(recipient, value: (), now: dependencies.now())
        } else if reach == .someRelays {
            incompleteLookups.set(recipient, value: (), now: dependencies.now())
        }
        dependencies.unsubscribe(id)
        guard !dependencies.isStealth() else { return }
        send(lookup.heldWraps, to: recipient, isAnswered: isAnswered)
    }

    /// Sends wraps to the relays on the contact's known list. Without a list
    /// they are dropped when the contact has none, and wait when we cannot
    /// tell (`isAnswered` is false).
    private func send(_ heldWraps: [HeldWrap], to recipient: String, isAnswered: Bool) {
        let relays = store.dmRelays(forPubkeyHex: recipient)
        if !relays.isEmpty {
            heldWraps.forEach { dependencies.publish($0.wrap, relays) }
        } else if !isAnswered {
            waitingWraps.append(contentsOf: heldWraps)
            removeExpiredWaitingWraps()
            waitingWraps = Array(waitingWraps.suffix(Self.maxHeldWraps))
        }
    }

    private func takeWaitingWraps(for recipient: String) -> [HeldWrap] {
        removeExpiredWaitingWraps()
        let taken = waitingWraps.filter { $0.recipient == recipient }
        waitingWraps.removeAll { $0.recipient == recipient }
        return taken
    }

    private func removeExpiredWaitingWraps() {
        let now = dependencies.now()
        waitingWraps.removeAll { now.timeIntervalSince($0.since) >= Self.heldWrapLifetimeSeconds }
    }
}

extension TorURLSession.IsolationContext {
    /// Where relay lists are looked up. A lookup names a contact, so it stays
    /// off the connections that read the account's inbox.
    static let dmRelayListLookup = TorURLSession.IsolationContext.nostrGeo("relay-lists")
}
