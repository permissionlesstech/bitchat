import BitLogger
import Combine
import Foundation

/// Dependencies for location notes, allowing tests to stub relay/identity behavior.
struct LocationNotesDependencies: @unchecked Sendable {
    typealias RelayLookup = @MainActor (_ geohash: String, _ count: Int) -> [String]
    typealias Subscribe = @MainActor (_ filter: NostrFilter, _ id: String, _ relays: [String], _ handler: @escaping (NostrEvent) -> Void, _ onEOSE: (() -> Void)?) -> Void
    typealias Unsubscribe = @MainActor (_ id: String) -> Void
    typealias SendEvent = @MainActor (_ event: NostrEvent, _ relayUrls: [String]) -> Void
    typealias SendGeoEvent = @MainActor (_ event: NostrEvent, _ relayUrls: [String], _ geohash: String) -> Void

    var relayLookup: RelayLookup
    var subscribe: Subscribe
    var unsubscribe: Unsubscribe
    var sendEvent: SendEvent
    var deriveIdentity: (_ geohash: String) throws -> NostrIdentity
    var now: () -> Date
    // Fires when the geo relay directory refreshes; used to retry after "no relays".
    var relayDirectoryUpdates: AnyPublisher<Void, Never> = Empty(completeImmediately: false).eraseToAnyPublisher()
    /// Fires when Nostr relay connectivity comes back online so notes opened
    /// while offline (`.connecting`) refresh immediately without waiting for
    /// geo relays that were never added while activation was disallowed.
    var networkBecameAvailable: @MainActor () -> AnyPublisher<Void, Never> = {
        Empty(completeImmediately: false).eraseToAnyPublisher()
    }
    /// Whether any of the target relays has a live connection — distinguishes
    /// "loaded, empty" from "still connecting (Tor warming up)" when EOSE
    /// fires without data. Defaults to true so tests keep legacy behavior.
    var anyRelayConnected: @MainActor (_ relayUrls: [String]) -> Bool = { _ in true }
    /// Isolation-scoped live connectivity check for the place's own `.nostrGeo`
    /// sockets, so a connected DM socket at a shared URL cannot hide offline
    /// place sockets. Falls back to `anyRelayConnected` when unset in tests.
    var anyGeoRelayConnected: (@MainActor (_ relayUrls: [String], _ geohash: String) -> Bool)? = nil
    /// Whether outbound Nostr network activation is currently permitted.
    /// Defaults to true so existing unit tests keep legacy behavior.
    var activationAllowed: @MainActor () -> Bool = { true }
    /// Persistent primary Nostr identity used only when the user opts into
    /// posting with their public handle (`.publicHandle`).
    var publicIdentity: () throws -> NostrIdentity? = { nil }
    /// Publishes an event to the default relay set so followers also receive
    /// place posts signed with `.publicHandle`.
    var sendToDefaultRelays: @MainActor (_ event: NostrEvent) -> Void = { _ in }
    /// Hands a locally signed kind-1/kind-7 event to a nearby BLE gateway peer
    /// when internet relays are unreachable.
    var uplinkViaMesh: @MainActor (_ event: NostrEvent, _ geohash: String, _ mirrorToDefaultRelays: Bool) -> Bool = { _, _, _ in false }
    /// Rebroadcasts an inbound relay kind-1/kind-7 event onto the local BLE mesh
    /// when this device has Gateway Mode enabled.
    var rebroadcastToMesh: @MainActor (_ event: NostrEvent, _ geohash: String) -> Void = { _, _ in }
    var sendGeoEvent: SendGeoEvent? = nil

    private static let idBridge = NostrIdentityBridge.shared

    /// Panic-wipe hook: drop cached per-geohash secp256k1 keys held by the
    /// live dependencies bridge so post-panic feed posts cannot sign with
    /// pre-panic identities.
    static func clearCachedIdentitiesForPanic() {
        idBridge.clearInMemoryCaches()
    }

    /// Emits each time relay connectivity or network activation turns on.
    /// Both inputs replay their current value on subscribe. That first value is
    /// skipped: a manager opened while online already subscribed in `init`, and
    /// the replay made it refresh twice more.
    static func onlineTransitions(
        isConnected: AnyPublisher<Bool, Never>,
        activationAllowed: AnyPublisher<Bool, Never>
    ) -> AnyPublisher<Void, Never> {
        func turnsOn(_ flag: AnyPublisher<Bool, Never>) -> AnyPublisher<Void, Never> {
            flag
                .removeDuplicates()
                .dropFirst()
                .filter { $0 }
                .map { _ in () }
                .eraseToAnyPublisher()
        }
        return Publishers.Merge(turnsOn(isConnected), turnsOn(activationAllowed))
            .eraseToAnyPublisher()
    }

    static let live = LocationNotesDependencies(
        relayLookup: { geohash, count in
            GeoRelayDirectory.shared.closestRelays(toGeohash: geohash, count: count)
        },
        subscribe: { filter, id, relays, handler, onEOSE in
            // EOSE only ends the loading state and the subscription stays
            // open, so one slow geo relay must not hold the spinner for 10 s.
            NostrRelayManager.shared.subscribe(
                filter: filter,
                id: id,
                relayUrls: relays,
                allowsEOSEGrace: true,
                handler: handler,
                onEOSE: onEOSE
            )
        },
        unsubscribe: { id in
            NostrRelayManager.shared.unsubscribe(id: id)
        },
        sendEvent: { event, relays in
            NostrRelayManager.shared.sendEvent(event, to: relays)
        },
        deriveIdentity: { geohash in
            try idBridge.deriveIdentity(forGeohash: geohash)
        },
        now: { Date() },
        relayDirectoryUpdates: NotificationCenter.default
            .publisher(for: .geoRelayDirectoryDidRefresh)
            .map { _ in () }
            .eraseToAnyPublisher(),
        networkBecameAvailable: {
            onlineTransitions(
                isConnected: ObservationToken.publisher { NostrRelayManager.shared.isConnected },
                activationAllowed: ObservationToken.publisher { NetworkActivationService.shared.activationAllowed }
            )
        },
        anyRelayConnected: { relayUrls in
            NostrRelayManager.shared.isAnyRelayConnected(among: relayUrls)
        },
        anyGeoRelayConnected: { relayUrls, geohash in
            NostrRelayManager.shared.isAnyRelayConnected(
                among: relayUrls,
                isolationContext: .nostrGeo(geohash)
            )
        },
        activationAllowed: {
            NetworkActivationService.shared.activationAllowed
        },
        publicIdentity: {
            try idBridge.getCurrentNostrIdentity()
        },
        sendToDefaultRelays: { event in
            NostrRelayManager.shared.sendEvent(event, isolationContext: .nostrDM)
        },
        uplinkViaMesh: { event, geohash, mirrorToDefaultRelays in
            GatewayService.shared.uplinkViaMesh(
                event: event,
                geohash: geohash,
                mirrorToDefaultRelays: mirrorToDefaultRelays
            )
        },
        rebroadcastToMesh: { event, geohash in
            GatewayService.shared.rebroadcastRelayEvent(
                event,
                geohash: geohash,
                signatureAlreadyVerified: true
            )
        },
        sendGeoEvent: { event, relays, geohash in
            NostrRelayManager.shared.sendEvent(
                event,
                to: relays,
                isolationContext: .nostrGeo(geohash),
                routingGeohash: geohash
            )
        }
    )
}
