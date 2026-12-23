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
        /// Whether a relay could answer the lookup. EOSE also fires when none
        /// was reachable, and that must not count as "this contact has no list".
        var isLookupRelayConnected: @MainActor () -> Bool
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
                        handler: handler,
                        onEOSE: onEOSE
                    )
                },
                unsubscribe: { manager().unsubscribe(id: $0) },
                isLookupRelayConnected: {
                    manager().isAnyRelayConnected(
                        among: manager().defaultRelays,
                        isolationContext: .dmRelayListLookup
                    )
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

    private struct Lookup {
        let id: String
        var heldWraps: [NostrEvent]
        var foundList = false
    }

    static let shared = DMRelayListResolver()

    static let lookupCooldownSeconds: TimeInterval = 10 * 60
    static let maxConcurrentLookups = 8
    static let maxHeldWrapsPerLookup = 64

    private let dependencies: Dependencies
    private let store: NostrPeerInteropStore
    private var lookups: [String: Lookup] = [:]
    private var recentLookups = BoundedCache<String, Void>(capacity: 1024, ttl: lookupCooldownSeconds)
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
        if let running = lookups[recipient] {
            if running.heldWraps.count < Self.maxHeldWrapsPerLookup {
                lookups[recipient]?.heldWraps.append(wrap)
            }
            return
        }
        let now = dependencies.now()
        guard !recentLookups.contains(recipient, now: now),
              lookups.count < Self.maxConcurrentLookups else {
            publish(wrap, recipient: recipient)
            return
        }
        recentLookups.set(recipient, value: (), now: now)
        startLookup(for: recipient, holding: wrap)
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
        recentLookups.removeAll()
        ids.forEach(dependencies.unsubscribe)
    }

    private func startLookup(for recipient: String, holding wrap: NostrEvent) {
        let id = "dm-relays-\(UUID().uuidString.prefix(8))"
        // Registered first: `subscribe` can report EOSE before it returns.
        lookups[recipient] = Lookup(id: id, heldWraps: [wrap])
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
        if !lookup.foundList, !dependencies.isLookupRelayConnected() {
            recentLookups.remove(recipient)
        }
        dependencies.unsubscribe(id)
        guard !dependencies.isStealth() else { return }
        for wrap in lookup.heldWraps {
            publish(wrap, recipient: recipient)
        }
    }

    private func publish(_ wrap: NostrEvent, recipient: String) {
        let relays = store.dmRelays(forPubkeyHex: recipient)
        guard !relays.isEmpty else { return }
        dependencies.publish(wrap, relays)
    }
}

extension TorURLSession.IsolationContext {
    /// Where relay lists are looked up. A lookup names a contact, so it stays
    /// off the connections that read the account's inbox.
    static let dmRelayListLookup = TorURLSession.IsolationContext.nostrGeo("relay-lists")
}
