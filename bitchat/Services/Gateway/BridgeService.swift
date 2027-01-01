//
// BridgeService.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import Combine
import Foundation
import Observation

/// Policy engine for the mesh bridge: an opt-in stitcher of disjoint BLE
/// mesh islands that share a place. While the toggle is on, this device's
/// public mesh messages are additionally signed (with a derived, unlinkable
/// per-cell Nostr identity) as rendezvous events for the local geohash cell
/// and published to the cell's deterministic geo relays — directly when we
/// have internet, or deposited with a bridge gateway peer over a directed
/// `toBridge` carrier when we are mesh-only. Inbound rendezvous events from
/// other islands render into the mesh timeline marked as bridged.
///
/// A device with BOTH this toggle and the gateway toggle on serves the
/// island: it accepts `toBridge` deposits, publishes them, and rebroadcasts
/// remote rendezvous events onto the mesh as `fromBridge` carriers so
/// mesh-only peers see across the bridge too.
///
/// Consent model:
/// - Nothing crosses a bridge unless its author signed it for the bridge:
///   gateways carry only finished, Schnorr-signed rendezvous events, so a
///   neighbor's gateway cannot exfiltrate radio-only traffic. The per-message
///   "nearby only" flag simply skips composing a rendezvous copy.
/// - Receiving over radio (`fromBridge` carriers) is always on — it is
///   passive and leaks nothing. Subscribing over the internet (which reveals
///   the coarse cell to relays) and publishing both require the toggle.
///
/// Loop-prevention rules (adapted from `GatewayService`, unit-tested):
/// 1. An event learned from a `fromBridge` mesh broadcast is never published
///    and never rebroadcast (`meshBroadcastEventIDs`) — a second bridge
///    gateway on the same island cannot echo mesh-carried traffic.
/// 2. An event this device published (own messages or uplinked deposits,
///    `publishedEventIDs`) is never downlink-rebroadcast: it originated on
///    this island, so our own relay subscription redelivering it must not
///    double BLE airtime.
/// 3. A subscription event is rebroadcast at most once
///    (`rebroadcastEventIDs`, marked after send), and never when the island
///    already holds the radio copy (`isMessageSeenLocally` on the event's
///    mesh message ID) — remote islands' traffic is the only thing worth
///    airtime.
/// Receivers key bridge rows by the signed Nostr event ID. The event's `m` tag
/// is only a radio-copy hint: anyone can copy it into an event of their own,
/// so it cannot authenticate the event signer, and letting it own the timeline
/// ID would allow a different signer to front-run the genuine event's dedup
/// slot. The hint is a tag derived from the radio packet's signature
/// (`MeshMessageIdentity.radioCopyTag`), which names no device; events from
/// earlier releases and from Android carry the mesh sender ID and wire
/// timestamp instead, and those are still read.
/// When the radio copy is already present the hint avoids duplicate rendering
/// and downlink airtime. If the bridge copy wins the race, a later
/// authenticated radio copy replaces every bridge row that claimed the same
/// hint; the untrusted hint can therefore merge a duplicate but can never
/// suppress the radio-authenticated origin.
///
/// All dependencies are closure-injected (repo convention) so the policy
/// layer is unit-testable without relays, radios, or CoreLocation.
@Observable
@MainActor
final class BridgeService {
    enum Limits {
        /// Uplink deposits held while relays are unreachable.
        static let maxQueuedUplinks = 20
        static let maxQueuedUplinksPerDepositor = 5
        /// Uplink deposits accepted per depositor per minute.
        static let uplinkEventsPerMinutePerDepositor = 10
        /// Downlink mesh rebroadcasts per minute — BLE airtime is precious,
        /// and bridge traffic shares the radio with everything else.
        static let downlinkEventsPerMinute = 20
        static let maxPendingDownlinks = 30
        /// Accepted clock skew for a rendezvous event.
        static let maxEventAgeSeconds: TimeInterval = 15 * 60
        /// Bounded loop-prevention ID caches (oldest evicted).
        static let maxTrackedEventIDs = 512
        /// Keep radio-replacement aliases for every bridge row that can still
        /// be visible in the bounded mesh timeline. Retiring an alias earlier
        /// would let valid high-volume ingress delete otherwise visible
        /// history merely to preserve the radio-wins invariant.
        static let maxTrackedRadioAliases = TransportConfig.meshTimelineCap
        /// Presence heartbeat cadence while the bridge is active.
        static let presenceIntervalSeconds: TimeInterval = 4 * 60
        /// A rendezvous participant counts toward "via bridge" for this long
        /// after their last event.
        static let participantFreshnessSeconds: TimeInterval = 10 * 60
        /// Relay ingress is adversarial: bound both accepted work and the
        /// people-sheet state even when an attacker rotates signing keys.
        static let inboundEventsPerMinute = 600
        static let inboundEventsPerMinutePerSigner = 120
        /// Cheap pre-crypto gate for both valid and invalid ingress. Without
        /// it, invalid carrier events could force unbounded Schnorr work while
        /// never reaching the accepted-event limiter below.
        static let signatureVerificationAttemptsPerMinute = 720
        static let maxParticipants = 128
        /// Content cap, matching the public-message pipeline's own limit.
        static let maxContentBytes = 16_000
        /// Geohash-cell precision of the rendezvous (neighborhood, ~1.2 km).
        static let cellPrecision = 6
    }

    /// A validated rendezvous message ready for the timeline.
    struct InboundBridgeMessage {
        let messageID: String
        /// The radio copy this event claims to duplicate: the key of a
        /// radio-copy tag, or the mesh message ID that an older sender's
        /// coordinates derive. Unauthenticated, so it can only be used to
        /// notice that a verified radio copy is already present; it never
        /// owns bridge dedup.
        let radioMessageIDHint: String?
        let senderNickname: String
        let participantNickname: String?
        let senderPubkey: String
        let content: String
        let timestamp: Date
    }

    /// A person currently visible across the bridge (fresh, not attributed
    /// to the local island), for the people sheet.
    struct BridgedParticipant: Identifiable, Equatable {
        let pubkey: String
        let nickname: String?
        let lastSeen: Date
        var id: String { pubkey }
        /// Geohash-chat convention: nickname#last-4-of-pubkey, so two remote
        /// "anon"s stay distinguishable.
        var displayName: String {
            (nickname?.trimmedOrNilIfEmpty ?? "anon") + "#" + String(pubkey.suffix(4))
        }
    }

    static let shared = BridgeService()

    /// The user toggle. While true this device publishes its own public mesh
    /// messages to the rendezvous and subscribes to it when online.
    private(set) var isEnabled: Bool
    /// Distinct rendezvous participants seen within the freshness window.
    /// Radio-copy hints never alter signer locality: their public coordinates
    /// can suppress a duplicate row but cannot authenticate a Nostr signer.
    private(set) var bridgedPeerCount: Int = 0
    /// The people behind the count, newest activity first.
    private(set) var bridgedParticipants: [BridgedParticipant] = []
    /// The rendezvous cell currently in use, when the bridge is active.
    private(set) var activeCell: String?
    /// Per-session compose flag: while true, outgoing messages stay on the
    /// radio — no rendezvous copy is composed, so no gateway can carry them.
    var nearbyOnly: Bool = false

    // MARK: Wiring (set once by the bootstrapper; fakes in tests)

    /// Publishes a signed event to the geo relays for a cell.
    /// `fromOwnLocation` is true only for this device's own events in a cell
    /// from its own location fix; carried peer events pass false.
    @ObservationIgnored var publishToRelays: (@MainActor (_ event: NostrEvent, _ cell: String, _ fromOwnLocation: Bool) -> Void)?
    /// Opens the rendezvous subscription for (cell + neighbors); events are
    /// fed back via `handleRendezvousEvent`.
    @ObservationIgnored var openSubscription: (@MainActor ([String]) -> Void)?
    /// Closes the rendezvous subscription.
    @ObservationIgnored var closeSubscription: (@MainActor () -> Void)?
    /// Whether the rendezvous subscription is currently registered on the
    /// relay manager. When `false` after an offline → online transition,
    /// `ensureSubscriptionOpen()` re-opens it.
    @ObservationIgnored var isSubscriptionRegistered: (@MainActor () -> Bool)?
    /// Whether any Nostr relay connection is currently working.
    @ObservationIgnored var relaysConnected: (@MainActor () -> Bool)?
    /// The local neighborhood cell from CoreLocation, if permitted.
    @ObservationIgnored var locationCell: (@MainActor () -> String?)?
    /// Asks the location layer for a fresh one-shot fix. The bridge must
    /// pump location itself: channel data otherwise only flows while some
    /// other feature (channels sheet, location notes) happens to be active —
    /// a field failure mode where the bridge silently never got a cell.
    @ObservationIgnored var requestLocationFix: (@MainActor () -> Void)?
    /// A rendezvous cell advertised by a reachable mesh bridge peer's
    /// announce — lets a mesh-only, location-less device still compose
    /// correctly tagged events.
    @ObservationIgnored var meshAdvertisedCell: (@MainActor () -> String?)?
    /// Sends an encoded `toBridge` carrier directed to a bridge peer.
    @ObservationIgnored var sendToBridgePeer: (@MainActor (Data, PeerID) -> Bool)?
    /// Reachable mesh peers advertising the `.bridge` capability.
    @ObservationIgnored var availableBridgePeers: (@MainActor () -> [PeerID])?
    /// Broadcasts an encoded `fromBridge` carrier on the mesh.
    @ObservationIgnored var broadcastToMesh: (@MainActor (Data) -> Void)?
    /// Delivers a validated inbound bridge message to the mesh timeline.
    @ObservationIgnored var injectInbound: (@MainActor (InboundBridgeMessage) -> Void)?
    /// Removes a previously injected bridge row when an authenticated radio
    /// copy arrives later. The UI hook also discards a not-yet-flushed row.
    @ObservationIgnored var removeInjectedInbound: (@MainActor (String) -> Void)?
    /// Exact liveness check for a mesh timeline row, by message ID, in either
    /// the pending UI pipeline or bounded conversation store: a bridge row
    /// this service injected, or the row of a radio message it was told
    /// about. Alias pruning may discard proof only after the corresponding
    /// row is already gone, and the radio-copy tag of a radio row is kept
    /// until then.
    @ObservationIgnored var isInjectedInboundPresent: (@MainActor (String) -> Bool)?
    /// True when the mesh timeline already holds this message ID (the radio
    /// copy) — used to skip pointless downlink airtime.
    @ObservationIgnored var isMessageSeenLocally: (@MainActor (String) -> Bool)?
    /// The radio-copy tag of a public mesh message this device has just sent,
    /// by message ID. The transport signs the packet off the main actor, so
    /// the tag (nil when no packet was signed) comes back in a callback.
    @ObservationIgnored var sentRadioCopyTag: (@MainActor (String, @escaping @MainActor @Sendable (String?) -> Void) -> Void)?
    /// Derives the unlinkable per-cell rendezvous identity.
    @ObservationIgnored var deriveIdentity: (@MainActor (String) throws -> NostrIdentity)?
    /// Local nickname for the `n` tag.
    @ObservationIgnored var myNickname: (@MainActor () -> String)?
    /// Fired on toggle changes (advertise/withdraw `.bridge` + re-announce).
    @ObservationIgnored var onEnabledChanged: (@MainActor (Bool) -> Void)?
    /// Fired when the active rendezvous cell changes (including to nil) so
    /// the announce advertisement stays current.
    @ObservationIgnored var onActiveCellChanged: (@MainActor (String?) -> Void)?
    /// Schedules a closure after a delay; nil arms a real `Task`. Injected so
    /// timers are deterministic in tests.
    @ObservationIgnored var scheduleTimer: (@MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void)?

    // MARK: State

    @ObservationIgnored private let relayEngine: CarrierRelayEngine
    /// Timeline message IDs already injected (either arrival path).
    @ObservationIgnored private var injectedMessageIDs: BoundedIDSet
    /// Signed relay/carrier events already accepted. Kept separate from the
    /// loop caches so a mesh arrival can still mark loop suppression even when
    /// the relay copy won the race.
    @ObservationIgnored private var receivedEventIDs: BoundedIDSet
    /// Authenticated radio IDs observed this session. These close the
    /// bridge-first race even before the UI pipeline flushes its radio row.
    @ObservationIgnored private var observedRadioMessageIDs: BoundedIDSet
    /// The radio-copy tags of those messages, as hints: the latest arrivals,
    /// as many as the timeline has rows, whether or not the message became
    /// a row.
    @ObservationIgnored private var observedRadioCopyTags: BoundedIDSet
    /// hint -> the message ID of the radio row its packet became. The
    /// timeline lookup knows message IDs only, and the timeline does not let
    /// rows go in the order they arrived, so the set above can forget the
    /// tag of a row that is still shown. A row that is in the timeline, or
    /// on its way there, keeps its tag here. In memory only: a tag is never
    /// logged or stored.
    @ObservationIgnored private var rowRadioCopyTags: [String: String] = [:]
    /// The same hints, first heard first.
    @ObservationIgnored private var rowRadioCopyTagOrder: [String] = []
    @ObservationIgnored private var nextRowRadioCopyTagPruneThreshold: Int = BridgeService.rowRadioCopyTagPruneThreshold(keeping: 0)
    /// How many radio-copy tags are held for rows: a count, so that the
    /// bound can be checked without handing out a tag.
    var rowRadioCopyTagCount: Int {
        rowRadioCopyTags.count
    }
    /// event ID -> untrusted radio hint. Event IDs own bridge
    /// dedup; this bounded reverse index is used only to replace bridge rows
    /// after the genuine radio packet has authenticated successfully.
    @ObservationIgnored private var injectedRadioAliases: [String: String] = [:]
    @ObservationIgnored private var injectedEventIDsByRadioID: [String: Set<String>] = [:]
    @ObservationIgnored private var injectedRadioAliasOrder: [String] = []
    @ObservationIgnored private var nextAliasPruneThreshold: Int = Limits.maxTrackedRadioAliases + max(1, Limits.maxTrackedRadioAliases / 4)

    /// Cells the rendezvous subscription covers (own + neighbor ring).
    @ObservationIgnored private(set) var subscribedCells: Set<String> = []
    /// Whether `activeCell` came from this device's own location fix rather
    /// than a nearby bridge peer's announce.
    @ObservationIgnored private var activeCellFromOwnLocation = false
    /// Whether the active (or resolved) rendezvous cell derives from this
    /// device's own location fix, so this device's own queued sends for it
    /// drop on revocation while peer-advertised bridging keeps working
    /// without location access.
    var isCurrentCellFromOwnLocation: Bool {
        if activeCell != nil {
            return activeCellFromOwnLocation
        }
        return resolveCell()?.fromOwnLocation ?? false
    }
    @ObservationIgnored private var inboundEventTimes: [Date] = []
    @ObservationIgnored private var inboundEventTimesBySigner: [String: [Date]] = [:]
    @ObservationIgnored private var signatureVerificationTokens = Double(Limits.signatureVerificationAttemptsPerMinute)
    @ObservationIgnored private var signatureVerificationLastRefillAt: Date?
    @ObservationIgnored private var presenceTimerArmed = false
    @ObservationIgnored private var presenceTimerTask: Task<Void, Never>?
    @ObservationIgnored private var lastPresenceAt = Date.distantPast
    /// Raised each time the bridge goes off (switched off, Stealth Mode, a
    /// panic reset) and each time it loses the cell of this device's own
    /// location. An outgoing copy that still waits for its radio-copy tag
    /// then stays unsent, also when the bridge or the location is back by the
    /// time the tag arrives.
    @ObservationIgnored private var outgoingGeneration: UInt64 = 0

    /// pubkey -> (lastSeen, last known nickname).
    @ObservationIgnored private var participants: [String: (lastSeen: Date, nickname: String?)] = [:]
    @ObservationIgnored private var oldestParticipantSeenAt: Date = .distantFuture

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let verifyEventSignature: (NostrEvent) -> Bool
    @ObservationIgnored private var privacyModeCancellable: AnyCancellable?
    private static let enabledKey = "bridge.userEnabled"

    var queuedUplinks: [CarrierRelayEngine.QueuedUplink] {
        relayEngine.queuedUplinks
    }

    private static func effectiveEnabled(in defaults: UserDefaults) -> Bool {
        if PrivacyModeSettings.currentMode(in: defaults) == .stealth {
            return false
        }
        return defaults.bool(forKey: enabledKey)
    }

    init(
        defaults: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init,
        verifyEventSignature: @escaping (NostrEvent) -> Bool = { $0.isValidSignature() },
        notificationCenter: NotificationCenter = .default
    ) {
        self.defaults = defaults
        self.now = now
        self.verifyEventSignature = verifyEventSignature
        self.isEnabled = Self.effectiveEnabled(in: defaults)
        self.relayEngine = CarrierRelayEngine(
            config: .init(
                maxQueuedUplinks: Limits.maxQueuedUplinks,
                maxQueuedUplinksPerDepositor: Limits.maxQueuedUplinksPerDepositor,
                uplinkEventsPerMinutePerDepositor: Limits.uplinkEventsPerMinutePerDepositor,
                downlinkEventsPerMinute: Limits.downlinkEventsPerMinute,
                maxPendingDownlinks: Limits.maxPendingDownlinks,
                maxEventAgeSeconds: Limits.maxEventAgeSeconds,
                maxTrackedEventIDs: Limits.maxTrackedEventIDs
            ),
            now: now
        )
        self.injectedMessageIDs = BoundedIDSet(capacity: Limits.maxTrackedEventIDs)
        self.receivedEventIDs = BoundedIDSet(capacity: Limits.maxTrackedEventIDs)
        self.observedRadioMessageIDs = BoundedIDSet(capacity: Limits.maxTrackedEventIDs)
        self.observedRadioCopyTags = BoundedIDSet(capacity: TransportConfig.meshTimelineCap)
        self.privacyModeCancellable = Self.subscribePrivacyModeChanges(
            center: notificationCenter,
            service: self
        )
    }

    private nonisolated static func subscribePrivacyModeChanges(
        center: NotificationCenter,
        service: BridgeService
    ) -> AnyCancellable {
        center
            .publisher(for: PrivacyModeSettings.didChangeNotification)
            .sink { [weak service] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        service?.syncWithPrivacyMode()
                    }
                } else {
                    Task { @MainActor [weak service] in
                        service?.syncWithPrivacyMode()
                    }
                }
            }
    }

    deinit {
        presenceTimerTask?.cancel()
    }

    // MARK: - Toggle & lifecycle

    func setEnabled(_ enabled: Bool) {
        // Stealth Mode disables Mesh Bridge so the device does not advertise
        // rendezvous geohash cells or carry internet traffic for nearby peers.
        if enabled && PrivacyModeSettings.currentMode(in: defaults) == .stealth {
            return
        }
        defaults.set(enabled, forKey: Self.enabledKey)
        applyEnabledState(enabled)
    }

    private func syncWithPrivacyMode() {
        applyEnabledState(Self.effectiveEnabled(in: defaults))
    }

    private func applyEnabledState(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        if !enabled {
            outgoingGeneration &+= 1
            presenceTimerTask?.cancel()
            presenceTimerTask = nil
            presenceTimerArmed = false
            relayEngine.clearQueuesOnDisable()
            inboundEventTimes.removeAll()
            inboundEventTimesBySigner.removeAll()
            participants.removeAll()
            oldestParticipantSeenAt = .distantFuture
            bridgedPeerCount = 0
            bridgedParticipants = []
        }
        SecureLogger.info("🌉 Bridge mode \(enabled ? "enabled" : "disabled")", category: .courier)
        refreshRendezvous()
        onEnabledChanged?(enabled)
    }

    /// Panic-wipe hook: disable bridge mode, clear its persisted toggle, drop
    /// queued uplinks/downlinks, forget the active cell and remote participants,
    /// and reset all loop-prevention caches.
    func resetForPanic() {
        if activeCell != nil || !subscribedCells.isEmpty {
            closeSubscription?()
        }
        isEnabled = false
        outgoingGeneration &+= 1
        nearbyOnly = false
        defaults.removeObject(forKey: Self.enabledKey)
        activeCell = nil
        activeCellFromOwnLocation = false
        subscribedCells = []
        relayEngine.resetForPanic()
        presenceTimerTask?.cancel()
        presenceTimerTask = nil
        presenceTimerArmed = false
        lastPresenceAt = .distantPast
        inboundEventTimes.removeAll(keepingCapacity: false)
        inboundEventTimesBySigner.removeAll(keepingCapacity: false)
        signatureVerificationTokens = Double(Limits.signatureVerificationAttemptsPerMinute)
        signatureVerificationLastRefillAt = nil
        participants.removeAll(keepingCapacity: false)
        oldestParticipantSeenAt = .distantFuture
        bridgedPeerCount = 0
        bridgedParticipants = []
        injectedMessageIDs = BoundedIDSet(capacity: Limits.maxTrackedEventIDs)
        receivedEventIDs = BoundedIDSet(capacity: Limits.maxTrackedEventIDs)
        observedRadioMessageIDs = BoundedIDSet(capacity: Limits.maxTrackedEventIDs)
        observedRadioCopyTags = BoundedIDSet(capacity: TransportConfig.meshTimelineCap)
        rowRadioCopyTags.removeAll(keepingCapacity: false)
        rowRadioCopyTagOrder.removeAll(keepingCapacity: false)
        nextRowRadioCopyTagPruneThreshold = Self.rowRadioCopyTagPruneThreshold(keeping: 0)
        injectedRadioAliases.removeAll(keepingCapacity: false)
        injectedEventIDsByRadioID.removeAll(keepingCapacity: false)
        injectedRadioAliasOrder.removeAll(keepingCapacity: false)
        nextAliasPruneThreshold = Limits.maxTrackedRadioAliases + max(1, Limits.maxTrackedRadioAliases / 4)
        onEnabledChanged?(false)
    }

    /// Recomputes the active cell and (re)opens or closes the subscription.
    /// Call on toggle changes, location updates, and relay connectivity
    /// changes; idempotent.
    func refreshRendezvous() {
        let resolved = isEnabled ? resolveCell() : nil
        let cell = resolved?.cell
        let fromOwnLocation = resolved?.fromOwnLocation ?? false
        // Location access ended, or the last fix is gone: a copy that still
        // waits for its tag stays unsent, also when the location comes back.
        if activeCellFromOwnLocation, !fromOwnLocation {
            outgoingGeneration &+= 1
        }
        // No cell yet: ask for a fix — the availableChannels change re-enters
        // here once it lands.
        if isEnabled, cell == nil {
            requestLocationFix?()
        }
        guard cell != activeCell else {
            activeCellFromOwnLocation = fromOwnLocation
            // The maintenance timer must run even cell-less: it is what
            // retries the location fix (launch races the permission
            // callback, so the first request can silently no-op).
            if isEnabled { armPresenceTimerIfNeeded() }
            return
        }
        if activeCell != nil {
            closeSubscription?()
            subscribedCells = []
        }
        activeCell = cell
        activeCellFromOwnLocation = fromOwnLocation
        onActiveCellChanged?(cell)
        guard let cell else {
            if isEnabled { armPresenceTimerIfNeeded() }
            return
        }
        // Own cell + neighbors: islands straddling a cell edge still meet.
        // Publishes go to the own cell only; symmetric because both sides
        // subscribe to each other's cell via the neighbor ring.
        if openRendezvousSubscription(for: cell) {
            SecureLogger.info("🌉 Bridge: rendezvous open for cell \(cell)", category: .courier)
            publishPresence()
        }
        armPresenceTimerIfNeeded()
    }

    /// Re-opens the rendezvous subscription when relays come back online or
    /// the geo relay directory loads after the initial `openSubscription` call
    /// was skipped. Idempotent when already registered.
    func ensureSubscriptionOpen() {
        guard isEnabled, let cell = activeCell else { return }
        if isSubscriptionRegistered?() == true { return }
        if openRendezvousSubscription(for: cell) {
            SecureLogger.info("🌉 Bridge: restored rendezvous subscription for cell \(cell)", category: .courier)
        }
    }

    @discardableResult
    private func openRendezvousSubscription(for cell: String) -> Bool {
        let cells = [cell] + Geohash.neighbors(of: cell)
        subscribedCells = Set(cells)
        openSubscription?(cells)
        guard isEnabled else {
            subscribedCells = []
            return false
        }
        guard activeCell == cell else {
            return false
        }
        guard isSubscriptionRegistered?() ?? true else {
            subscribedCells = []
            return false
        }
        return true
    }

    /// Discovery can create the bridge's first socket. Open before flushing,
    /// which remains gated on a live relay connection.
    func handleRelayDirectoryRefresh() {
        ensureSubscriptionOpen()
        flushQueuedUplinks()
    }

    /// The rendezvous cell: our own location when we have it, else the cell
    /// a reachable bridge gateway advertises in its announce.
    private func resolveCell() -> (cell: String, fromOwnLocation: Bool)? {
        if let rawOwn = locationCell?(),
           Geohash.isValidGeohash(rawOwn),
           rawOwn.utf8.count >= Limits.cellPrecision {
            return (String(rawOwn.lowercased().prefix(Limits.cellPrecision)), true)
        }
        if let rawAdvertised = meshAdvertisedCell?(),
           Geohash.isValidGeohash(rawAdvertised),
           rawAdvertised.utf8.count >= Limits.cellPrecision {
            return (String(rawAdvertised.lowercased().prefix(Limits.cellPrecision)), false)
        }
        return nil
    }

    /// What `locationCell` should return: the neighborhood channel from this
    /// device's last location fix, or nil while location access is not
    /// authorized. Revoking access clears the channel list too, but the
    /// cell is published to relays, so it is checked here as well rather
    /// than trusting that list to be current.
    static func ownLocationCell(
        from channels: [GeohashChannel],
        permission: LocationChannelManager.PermissionState
    ) -> String? {
        guard permission == .authorized else { return nil }
        return channels.first { $0.level == .neighborhood }?.geohash
    }

    // One switch does the right thing: while bridging, a device with
    // internet automatically serves its island (accepts deposits, carries
    // remote messages onto the radio). The marginal cost over bridging
    // yourself is small — the relay connections and subscription already
    // exist for you — and a separate "serve others" lever proved to be a
    // silent trap for mesh-only neighbors.

    // MARK: - Outgoing (sender role)

    /// Composes and ships the bridged copy of an outgoing public mesh
    /// message. Call after the radio send; no-op when the bridge is off,
    /// no cell is known, or the message was flagged nearby-only upstream.
    /// `senderPeerID`/`timestamp` are the origin coordinates of the radio
    /// send. They (with the content) derive the mesh message ID, which is
    /// used here only to ask the transport for the radio packet's tag: the
    /// copy carries that tag, and neither the coordinates nor the ID.
    func bridgeOutgoing(content: String, senderPeerID: PeerID, timestamp: Date) {
        guard isEnabled, !nearbyOnly, let cell = activeCell ?? resolveCell()?.cell else { return }
        guard content.utf8.count <= Limits.maxContentBytes else { return }
        // Where the cell came from when the user sent the message. A nearby
        // bridge can advertise the same cell, so that can change while the
        // cell stays the same.
        let cellFromOwnLocation = isCurrentCellFromOwnLocation
        guard let sentRadioCopyTag else {
            publishOutgoing(content: content, cell: cell, cellFromOwnLocation: cellFromOwnLocation, radioCopyTag: nil)
            return
        }
        let radioMessageID = MeshMessageIdentity.stableID(
            senderIDHex: senderPeerID.toShort().id,
            timestampMs: MeshMessageIdentity.millisecondTimestamp(timestamp),
            content: content
        )
        // The tag comes on a later main-actor turn. A copy from before the
        // bridge went off is not published once it is on again, and is not
        // signed with the identity of after a panic reset.
        let generation = outgoingGeneration
        sentRadioCopyTag(radioMessageID) { [weak self] tag in
            guard let self, self.outgoingGeneration == generation else { return }
            self.publishOutgoing(content: content, cell: cell, cellFromOwnLocation: cellFromOwnLocation, radioCopyTag: tag)
        }
    }

    /// Second half of `bridgeOutgoing`, once the radio packet's tag is known.
    /// The bridge can have been switched off, or have lost or changed its
    /// cell, while the transport signed the packet; the copy then stays
    /// unsent. So does a copy for the cell of this device's own location once
    /// that location is no longer available, as after location access is
    /// revoked, even when a nearby bridge advertises the same cell.
    private func publishOutgoing(
        content: String,
        cell: String,
        cellFromOwnLocation: Bool,
        radioCopyTag tag: String?
    ) {
        guard isEnabled, (activeCell ?? resolveCell()?.cell) == cell else { return }
        guard !cellFromOwnLocation || resolveCell()?.fromOwnLocation == true else { return }
        guard let identity = try? deriveIdentity?(cell),
              let event = try? NostrProtocol.createBridgeMeshEvent(
                content: content,
                cell: cell,
                senderIdentity: identity,
                nickname: myNickname?(),
                radioCopyTag: tag
              ) else {
            SecureLogger.error("🌉 Bridge: failed to compose rendezvous event", category: .courier)
            return
        }
        relayEngine.publishedEventIDs.insert(event.id)
        injectedMessageIDs.insert(event.id) // our own timeline already has it
        if relaysConnected?() ?? false {
            publishToRelays?(event, cell, cellFromOwnLocation)
        } else if let carrier = NostrCarrierPacket(direction: .toBridge, geohash: cell, event: event),
                  let payload = carrier.encode(),
                  let gateway = availableBridgePeers?().first {
            if sendToBridgePeer?(payload, gateway) ?? false {
                SecureLogger.debug("🌉 Bridge: uplinked own event via gateway \(gateway.id.prefix(8))…", category: .courier)
            }
        }
    }

    /// Publishes a presence heartbeat so silent participants still register
    /// across the bridge. Throttled: several triggers (enable, cell change,
    /// relay reconnect) can coincide, and same-second heartbeats are
    /// byte-identical events anyway.
    func publishPresence() {
        guard isEnabled, let cell = activeCell, !subscribedCells.isEmpty, relaysConnected?() ?? false else { return }
        guard now().timeIntervalSince(lastPresenceAt) >= 30 else { return }
        lastPresenceAt = now()
        guard let identity = try? deriveIdentity?(cell),
              let event = try? NostrProtocol.createBridgePresenceEvent(cell: cell, senderIdentity: identity) else { return }
        relayEngine.publishedEventIDs.insert(event.id)
        publishToRelays?(event, cell, activeCellFromOwnLocation)
    }

    /// Maintenance heartbeat while bridging: presence, participant pruning,
    /// and a location retry. Runs with or without a cell — the cell-less
    /// case is exactly when the location retry matters.
    private func armPresenceTimerIfNeeded() {
        guard isEnabled, !presenceTimerArmed else { return }
        presenceTimerArmed = true
        let fire: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.presenceTimerArmed = false
            self.publishPresence()
            self.pruneParticipants()
            // Re-resolve the cell on every tick: nothing else re-reads a cell
            // taken from a bridge peer, so it must go once that peer is no
            // longer reachable. Without a cell this also asks for a fix,
            // which recovers a launch that raced the permission callback.
            let previousCell = self.activeCell
            self.refreshRendezvous()
            if self.activeCell == previousCell,
               self.subscribedCells.isEmpty || self.isSubscriptionRegistered?() == false {
                self.ensureSubscriptionOpen()
            }
            // Location refresh: migrates cells on a moving device.
            if self.activeCell != nil {
                self.requestLocationFix?()
            }
            self.armPresenceTimerIfNeeded()
        }
        if let scheduleTimer {
            scheduleTimer(Limits.presenceIntervalSeconds, fire)
        } else {
            presenceTimerTask?.cancel()
            presenceTimerTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Limits.presenceIntervalSeconds * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.presenceTimerTask = nil
                fire()
            }
        }
    }

    // MARK: - Subscription ingress (internet role)

    /// Entry point for every event the rendezvous subscription delivers.
    /// Handles presence accounting, timeline injection, and — when acting as
    /// the island's gateway — downlink rebroadcast.
    func handleRendezvousEvent(_ event: NostrEvent, signatureAlreadyVerified: Bool = false) {
        guard isEnabled else { return }
        // The subscription spans our cell + neighbors; trust only the
        // event's own signed `r` tag, and only within that ring.
        guard let cell = event.tags.first(where: { $0.count >= 2 && $0[0] == "r" })?[1],
              subscribedCells.contains(cell) else {
            return
        }
        // Events we published come back from our own subscription; they are
        // presence-neutral (we never count ourselves) and never re-injected
        // or rebroadcast. Two layers: the published-ID cache (this session)
        // and pubkey self-recognition — the rendezvous identity is derived
        // deterministically, so even after a relaunch wipes the cache our
        // own relay-backfilled events are recognized (field bug: own
        // pre-restart messages re-rendered as bridged).
        guard !relayEngine.publishedEventIDs.contains(event.id) else { return }
        if isOwnRendezvousEvent(event, cell: cell) {
            relayEngine.publishedEventIDs.insert(event.id) // never downlink it either
            return
        }
        guard signatureAlreadyVerified || (allowSignatureVerificationAttempt() && verifyEventSignature(event)) else { return }
        guard receivedEventIDs.insert(event.id), allowInboundEvent(from: event.pubkey) else { return }
        guard let kind = classify(event, cell: cell) else { return }

        switch kind {
        case .presence:
            recordParticipant(event.pubkey, nickname: nil)
        case .message(let message):
            let isLocalRadioCopy = message.radioMessageIDHint.map(radioCopyAlreadyPresent) ?? false
            if isLocalRadioCopy {
                // The public m-tag proves only that identical radio content is
                // already present, not that this Nostr signer authored it.
                // Skip the duplicate row without changing signer locality.
                SecureLogger.debug("🌉 Bridge: authenticated radio copy already present; bridge alias skipped", category: .courier)
            } else if inject(message) {
                recordParticipant(event.pubkey, nickname: message.participantNickname)
            }
            // Serving duty: carry remote islands' messages onto the radio for
            // mesh-only peers. Local-origin events are skipped — the island
            // already heard them (loop rule 3). The drain is jitter-delayed:
            // with every online bridger serving, the holdoff lets gateways
            // hear each other's broadcasts and skip duplicates.
            if !isLocalRadioCopy,
               !relayEngine.meshBroadcastEventIDs.contains(event.id),
               !relayEngine.rebroadcastEventIDs.contains(event.id),
               !relayEngine.hasPendingDownlink(event.id) {
                relayEngine.enqueuePendingDownlink(event: event, scope: cell)
                // Multi-gateway suppression window: enough spread for another
                // gateway's broadcast to land and mark the event mesh-carried.
                relayEngine.scheduleDownlinkDrainIfNeeded(
                    jitterDelay: Double.random(in: 0.2...1.5),
                    scheduleTimer: scheduleTimer,
                    onFire: { [weak self] in
                        self?.drainPendingDownlinks()
                    }
                )
            }
        }
    }

    /// Called only after the BLE public-message signature has authenticated.
    /// A bridge hint is not trusted enough to drop this radio row. Instead,
    /// the radio row wins and any earlier bridge aliases are removed, which
    /// gives both arrival orders one timeline row without restoring the
    /// origin-spoof vulnerability.
    ///
    /// `radioCopyTag` is the tag of that packet, as the transport delivered
    /// it with the message; nil when the message came without one. It is
    /// taken here and not asked for afterwards: the transport authenticates
    /// packets faster than the main actor takes them, and holds no tag for a
    /// message it has already handed over.
    func handleAuthenticatedRadioMessage(messageID: String, radioCopyTag: String?) {
        guard !messageID.isEmpty else { return }
        observedRadioMessageIDs.insert(messageID)
        removeBridgedCopies(claiming: messageID)
        // A current sender's bridged copy names the radio packet by its tag,
        // not by the coordinates that derive `messageID`.
        if let tag = radioCopyTag.flatMap(MeshMessageIdentity.normalizedRadioCopyTag) {
            let hint = Self.radioCopyHint(forTag: tag)
            observedRadioCopyTags.insert(hint)
            recordRowRadioCopyTag(hint: hint, radioMessageID: messageID)
            removeBridgedCopies(claiming: hint)
        }
    }

    /// The hint under which a radio-copy tag is tracked. No mesh message ID
    /// contains a colon, so a tag can only ever match a tag: an event cannot
    /// claim a radio copy by quoting an ID derived from public coordinates.
    private static func radioCopyHint(forTag tag: String) -> String {
        "tag:" + tag
    }

    private func removeBridgedCopies(claiming hint: String) {
        guard let eventIDs = injectedEventIDsByRadioID.removeValue(forKey: hint),
              !eventIDs.isEmpty else { return }
        for eventID in eventIDs {
            removeInjectedInbound?(eventID)
            injectedRadioAliases.removeValue(forKey: eventID)
        }
        // Leave removed IDs lazily tombstoned in `injectedRadioAliasOrder`;
        // `recordRadioAlias` compacts dead tombstones in amortized O(1).

        // A relay event can already be waiting inside the multi-gateway jitter
        // window. Remove it now so it cannot consume BLE airtime after the
        // authenticated radio packet proved this island already has a copy.
        relayEngine.removePendingDownlinks { item in
            guard case .message(let message)? = classify(item.event, cell: item.scope) else { return false }
            return message.radioMessageIDHint == hint
        }
    }

    // MARK: - Mesh carrier ingress (both roles)

    /// Entry point for received `nostrCarrier` packets with bridge
    /// directions. `directedToUs` is true for `toBridge` deposits addressed
    /// to this device; false for `fromBridge` broadcasts.
    func handleMeshCarrier(_ carrier: NostrCarrierPacket, from peerID: PeerID, directedToUs: Bool) {
        switch carrier.direction {
        case .toBridge:
            guard directedToUs else { return }
            handleUplinkDeposit(carrier, from: peerID)
        case .fromBridge:
            guard !directedToUs else { return }
            handleDownlinkBroadcast(carrier)
        case .toGateway, .fromGateway:
            return // GatewayService territory; routed there by the caller.
        }
    }

    // MARK: - Uplink (gateway role: mesh peer -> internet)

    private func handleUplinkDeposit(_ carrier: NostrCarrierPacket, from depositor: PeerID) {
        guard isEnabled else { return }
        // Cheap structural gates before any crypto, mirroring GatewayService.
        guard let (event, _) = structurallyValidEvent(from: carrier) else {
            SecureLogger.debug("🌉 Bridge: rejected deposit from \(depositor.id.prefix(8))… (failed validation)", category: .security)
            return
        }
        guard !relayEngine.isUplinkDuplicate(event.id) else {
            return
        }
        guard relayEngine.allowUplinkDeposit(from: depositor) else {
            SecureLogger.debug("🌉 Bridge: rate-limited deposit from \(depositor.id.prefix(8))…", category: .courier)
            return
        }
        guard allowSignatureVerificationAttempt(), verifyEventSignature(event) else {
            SecureLogger.debug("🌉 Bridge: rejected deposit from \(depositor.id.prefix(8))… (bad signature)", category: .security)
            return
        }
        if relaysConnected?() ?? false {
            publish(event, cell: carrier.geohash)
        } else {
            relayEngine.enqueueUplink(depositor: depositor, scope: carrier.geohash, event: event)
        }
        // No local injection: the depositor's radio broadcast already carried
        // the message to this island, including us.
    }

    /// Publish everything queued while relays were unreachable.
    func flushQueuedUplinks() {
        guard isEnabled, relaysConnected?() ?? false else { return }
        relayEngine.flushQueuedUplinks { event, cell in
            publish(event, cell: cell)
        }
    }

    private func publish(_ event: NostrEvent, cell: String) {
        relayEngine.publishedEventIDs.insert(event.id)
        // A carried event is a peer's, for the peer's cell. It says nothing
        // about this device's location, so revocation must not drop it.
        publishToRelays?(event, cell, false)
        SecureLogger.info("🌉 Bridge: published carried event \(event.id.prefix(8))… for cell \(cell)", category: .courier)
    }

    /// Bounds relay/carrier work independently of the downlink airtime budget.
    /// A valid signature proves control of one key, not that the sender is
    /// entitled to unbounded main-actor state or CPU.
    private func allowInboundEvent(from signer: String) -> Bool {
        let date = now()
        let cutoff = date.addingTimeInterval(-60)
        inboundEventTimes.removeAll { $0 < cutoff }
        guard inboundEventTimes.count < Limits.inboundEventsPerMinute else { return false }

        var signerTimes = inboundEventTimesBySigner[signer, default: []]
        signerTimes.removeAll { $0 < cutoff }
        guard signerTimes.count < Limits.inboundEventsPerMinutePerSigner else {
            inboundEventTimesBySigner[signer] = signerTimes
            return false
        }

        inboundEventTimes.append(date)
        signerTimes.append(date)
        inboundEventTimesBySigner[signer] = signerTimes
        if inboundEventTimesBySigner.count > Limits.maxTrackedEventIDs {
            inboundEventTimesBySigner = inboundEventTimesBySigner.filter { entry in
                entry.value.contains { $0 >= cutoff }
            }
        }
        return true
    }

    /// Bounds expensive signature checks before signer identity is trusted.
    /// Kept independent from accepted-event accounting so invalid events do
    /// not create signer state or poison any dedup cache.
    private func allowSignatureVerificationAttempt() -> Bool {
        let date = now()
        if let lastRefillAt = signatureVerificationLastRefillAt {
            let elapsed = max(0, date.timeIntervalSince(lastRefillAt))
            let refillPerSecond = Double(Limits.signatureVerificationAttemptsPerMinute) / 60
            signatureVerificationTokens = min(
                Double(Limits.signatureVerificationAttemptsPerMinute),
                signatureVerificationTokens + elapsed * refillPerSecond
            )
        }
        signatureVerificationLastRefillAt = date
        guard signatureVerificationTokens >= 1 else { return false }
        signatureVerificationTokens -= 1
        return true
    }

    // MARK: - Downlink (gateway role: internet -> mesh)

    private func drainPendingDownlinks() {
        relayEngine.drainPendingDownlinks(
            direction: .fromBridge,
            shouldSend: { [weak self] event, cell in
                guard let self else { return false }
                // Suppression recheck at send time: another gateway may have
                // broadcast this event, or the authenticated radio copy may have
                // arrived, during our jitter holdoff.
                guard !self.relayEngine.meshBroadcastEventIDs.contains(event.id),
                      !self.relayEngine.rebroadcastEventIDs.contains(event.id) else {
                    return false
                }
                if case .message(let message)? = self.classify(event, cell: cell),
                   let radioMessageID = message.radioMessageIDHint,
                   self.radioCopyAlreadyPresent(radioMessageID) {
                    return false
                }
                return true
            },
            send: { [weak self] payload, event in
                self?.broadcastToMesh?(payload)
                SecureLogger.debug("🌉 Bridge: downlinked remote event \(event.id.prefix(8))… onto the mesh", category: .courier)
            },
            scheduleTimer: scheduleTimer,
            onScheduledDrain: { [weak self] in
                self?.drainPendingDownlinks()
            }
        )
    }

    // MARK: - Downlink (receiver role: carried event arrives over radio)

    private func handleDownlinkBroadcast(_ carrier: NostrCarrierPacket) {
        // Reception is deliberately NOT gated on the toggle: it is passive
        // radio, and two phones side by side should not disagree about what
        // the channel said. Publishing/subscribing remain opt-in.
        guard let (event, kind) = structurallyValidEvent(from: carrier),
              !relayEngine.publishedEventIDs.contains(event.id),
              !relayEngine.meshBroadcastEventIDs.contains(event.id),
              !isOwnRendezvousEvent(event, cell: carrier.geohash),
              allowSignatureVerificationAttempt(),
              verifyEventSignature(event) else {
            return
        }
        // Mark after verification (a forged copy must not poison the cache),
        // even when the relay copy won the injection race: pending gateway
        // downlinks consult this cache and must stand down.
        let firstMeshArrival = relayEngine.meshBroadcastEventIDs.insert(event.id)
        guard firstMeshArrival,
              receivedEventIDs.insert(event.id),
              allowInboundEvent(from: event.pubkey) else { return }
        guard case .message(let message) = kind else {
            return
        }
        if inject(message) {
            recordParticipant(event.pubkey, nickname: message.participantNickname)
        }
    }

    // MARK: - Injection & participants

    @discardableResult
    private func inject(_ message: InboundBridgeMessage) -> Bool {
        guard injectedMessageIDs.insert(message.messageID) else { return false }
        guard !(message.radioMessageIDHint.map(radioCopyAlreadyPresent) ?? false) else {
            return false
        }
        SecureLogger.info("🌉 Bridge: injected bridged message \(message.messageID.prefix(8))… from \(message.senderNickname)", category: .courier)
        injectInbound?(message)
        if let radioMessageID = message.radioMessageIDHint {
            recordRadioAlias(
                eventID: message.messageID,
                radioMessageID: radioMessageID
            )
        }
        return true
    }

    private func radioCopyAlreadyPresent(_ hint: String) -> Bool {
        observedRadioMessageIDs.contains(hint)
            || observedRadioCopyTags.contains(hint)
            || rowRadioCopyTags[hint] != nil
            || (isMessageSeenLocally?(hint) ?? false)
    }

    private func recordRowRadioCopyTag(hint: String, radioMessageID: String) {
        guard rowRadioCopyTags[hint] == nil else { return }
        // Prune before the new tag goes in: the row of every tag already
        // here has been decided, and the caller enqueues this one's next.
        if rowRadioCopyTagOrder.count >= nextRowRadioCopyTagPruneThreshold {
            pruneRowRadioCopyTags()
        }
        rowRadioCopyTags[hint] = radioMessageID
        rowRadioCopyTagOrder.append(hint)
    }

    private func pruneRowRadioCopyTags() {
        // Arrival order and message timestamps are independent, and the
        // conversation cap trims by timestamp: a sync replay delivers older
        // messages after newer ones, and a message the app hides never
        // becomes a row. A cache that evicts the oldest arrival therefore
        // forgets the tag of a row that is still visible, and the bridged
        // copy of that row is then shown again and sent back to the mesh.
        // So this keeps the tag of every row that is present and releases
        // the others, which `observedRadioCopyTags` remembers as before. A
        // row keeps one tag, the first heard: a sender can sign the same
        // message any number of times, and every packet has its own tag.
        // The scan is amortized by a high-water threshold that grows with
        // what is kept, so a burst stays O(1) amortized per message.
        var retained: [String] = []
        retained.reserveCapacity(rowRadioCopyTagOrder.count)
        var rowsWithTag = Set<String>()
        for hint in rowRadioCopyTagOrder {
            if let radioMessageID = rowRadioCopyTags[hint],
               !rowsWithTag.contains(radioMessageID),
               isInjectedInboundPresent?(radioMessageID) ?? false {
                rowsWithTag.insert(radioMessageID)
                retained.append(hint)
            } else {
                rowRadioCopyTags.removeValue(forKey: hint)
            }
        }
        rowRadioCopyTagOrder = retained
        nextRowRadioCopyTagPruneThreshold = Self.rowRadioCopyTagPruneThreshold(keeping: retained.count)
    }

    /// The count of row tags at which the next pruning pass runs: a quarter
    /// above what the last pass kept, and no less than a quarter of a
    /// timeline above it.
    private nonisolated static func rowRadioCopyTagPruneThreshold(keeping kept: Int) -> Int {
        kept + max(1, TransportConfig.meshTimelineCap / 4, kept / 4)
    }

    private func recordRadioAlias(
        eventID: String,
        radioMessageID: String
    ) {
        guard injectedRadioAliases[eventID] == nil else { return }
        injectedRadioAliases[eventID] = radioMessageID
        injectedEventIDsByRadioID[radioMessageID, default: []].insert(eventID)
        injectedRadioAliasOrder.append(eventID)
        guard injectedRadioAliasOrder.count >= nextAliasPruneThreshold else { return }

        // Arrival order and signed event timestamps are independent. The
        // conversation cap trims by timestamp, so blindly evicting the oldest
        // alias could discard the proof for a still-visible row and then
        // actively delete that history. Prune only aliases whose exact row is
        // already absent; temporary overflow is safer than losing radio-wins
        // reconciliation for any visible bridge message. Amortize pruning via
        // a high-water threshold + backoff so sustained live bursts stay O(1)
        // amortized instead of rescanning on every insert.
        let beforeCount = injectedRadioAliasOrder.count
        var overflow = max(0, injectedRadioAliases.count - Limits.maxTrackedRadioAliases)
        var retained: [String] = []
        retained.reserveCapacity(beforeCount)
        for candidate in injectedRadioAliasOrder {
            guard injectedRadioAliases[candidate] != nil else {
                // Lazy tombstone removed by `handleAuthenticatedRadioMessage`.
                continue
            }
            if overflow > 0, let isInjectedInboundPresent, !isInjectedInboundPresent(candidate) {
                if let removedRadioID = injectedRadioAliases.removeValue(forKey: candidate) {
                    injectedEventIDsByRadioID[removedRadioID]?.remove(candidate)
                    if injectedEventIDsByRadioID[removedRadioID]?.isEmpty == true {
                        injectedEventIDsByRadioID.removeValue(forKey: removedRadioID)
                    }
                }
                overflow -= 1
            } else {
                retained.append(candidate)
            }
        }
        injectedRadioAliasOrder = retained
        let baseIncrement = max(1, Limits.maxTrackedRadioAliases / 4)
        if retained.count <= Limits.maxTrackedRadioAliases {
            nextAliasPruneThreshold = Limits.maxTrackedRadioAliases + baseIncrement
        } else {
            let reclaimed = beforeCount - retained.count
            let increment = (reclaimed * 10 < beforeCount)
                ? max(baseIncrement, retained.count / 4)
                : baseIncrement
            nextAliasPruneThreshold = retained.count + increment
        }
    }

    private func recordParticipant(_ pubkey: String, nickname: String?) {
        let timestamp = now()
        let cutoff = timestamp.addingTimeInterval(-Limits.participantFreshnessSeconds)
        if oldestParticipantSeenAt < cutoff {
            pruneExpiredParticipants(cutoff: cutoff)
        }
        if participants[pubkey] == nil, participants.count >= Limits.maxParticipants,
           let oldest = participants.min(by: { $0.value.lastSeen < $1.value.lastSeen })?.key {
            participants.removeValue(forKey: oldest)
        }
        let previous = participants[pubkey]
        // Presence events carry no nickname, so a known name is never
        // forgotten. Radio hints deliberately do not mutate this record.
        participants[pubkey] = (
            lastSeen: timestamp,
            nickname: nickname?.trimmedOrNilIfEmpty ?? previous?.nickname
        )
        if timestamp < oldestParticipantSeenAt {
            oldestParticipantSeenAt = timestamp
        }
        recomputeBridgedCount()
    }

    private func pruneParticipants() {
        let cutoff = now().addingTimeInterval(-Limits.participantFreshnessSeconds)
        if oldestParticipantSeenAt < cutoff {
            pruneExpiredParticipants(cutoff: cutoff)
        }
        recomputeBridgedCount()
    }

    private func pruneExpiredParticipants(cutoff: Date) {
        participants = participants.filter { $0.value.lastSeen >= cutoff }
        var minSeen = Date.distantFuture
        for entry in participants.values where entry.lastSeen < minSeen {
            minSeen = entry.lastSeen
        }
        oldestParticipantSeenAt = minSeen
    }

    private func recomputeBridgedCount() {
        let visible = participants
            .map { BridgedParticipant(pubkey: $0.key, nickname: $0.value.nickname, lastSeen: $0.value.lastSeen) }
            .sorted { $0.lastSeen > $1.lastSeen }
        if visible.count != bridgedPeerCount {
            bridgedPeerCount = visible.count
        }
        if visible != bridgedParticipants {
            bridgedParticipants = visible
        }
    }

    // MARK: - Validation

    private enum RendezvousKind {
        case message(InboundBridgeMessage)
        case presence
    }

    /// Classifies a structurally acceptable rendezvous event; nil rejects.
    private func classify(_ event: NostrEvent, cell: String) -> RendezvousKind? {
        guard relayEngine.isFresh(event),
              event.tags.contains(where: { $0.count >= 2 && $0[0] == "r" && $0[1] == cell }),
              Geohash.isValidGeohash(cell) else {
            return nil
        }
        switch event.kind {
        case NostrProtocol.EventKind.geohashPresence.rawValue:
            return .presence
        case NostrProtocol.EventKind.ephemeralEvent.rawValue:
            let content = event.content
            guard !content.trimmed.isEmpty, content.utf8.count <= Limits.maxContentBytes else { return nil }
            let nickname = event.tags.first(where: { $0.count >= 2 && $0[0] == "n" })?[1]
            // The `m` tag is for radio/bridge duplicate detection. From a
            // current sender it is `[radio-copy tag]`. Earlier releases and
            // Android send `[stable ID, sender ID, wire timestamp ms]`, from
            // which the radio copy's message ID is recomputed. Either
            // form is public and not cryptographically bound to this Nostr
            // signer, so it is never allowed to own bridge dedup. A copied
            // tag can at most make the attacker's own event look like a radio
            // duplicate; it cannot reserve the genuine signed event's
            // timeline ID.
            let m = event.tags.first(where: { $0.count >= 2 && $0[0] == "m" })
            let radioMessageIDHint: String?
            if let m, m.count >= 4, m[2].count == 16, m[2].allSatisfy(\.isHexDigit),
               let timestampMs = UInt64(m[3]) {
                radioMessageIDHint = MeshMessageIdentity.stableID(
                    senderIDHex: m[2],
                    timestampMs: timestampMs,
                    content: content
                )
            } else if let m, let tag = MeshMessageIdentity.normalizedRadioCopyTag(m[1]) {
                radioMessageIDHint = Self.radioCopyHint(forTag: tag)
            } else {
                radioMessageIDHint = nil
            }
            let baseNickname = nickname?.trimmedOrNilIfEmpty ?? "anon"
            return .message(InboundBridgeMessage(
                messageID: event.id,
                radioMessageIDHint: radioMessageIDHint,
                senderNickname: baseNickname + "#" + String(event.pubkey.suffix(4)),
                participantNickname: nickname?.trimmedOrNilIfEmpty,
                senderPubkey: event.pubkey,
                content: content,
                timestamp: Date(timeIntervalSince1970: TimeInterval(event.created_at))
            ))
        default:
            return nil
        }
    }

    /// Parse + size + cell + kind + `r` tag + freshness, with NO signature
    /// verification — callers dedup/rate-limit first, Schnorr-verify last.
    private func structurallyValidEvent(from carrier: NostrCarrierPacket) -> (event: NostrEvent, kind: RendezvousKind)? {
        guard carrier.eventJSON.count <= NostrCarrierPacket.maxEventJSONBytes,
              GatewayService.isValidGeohash(carrier.geohash),
              let event = carrier.event(),
              let kind = classify(event, cell: carrier.geohash) else {
            return nil
        }
        return (event, kind)
    }

    /// True when the event was signed by this device's own derived
    /// rendezvous identity for the cell. Survives relaunches (unlike the
    /// published-ID cache) because the derivation is deterministic; the
    /// underlying identity cache makes this cheap.
    private func isOwnRendezvousEvent(_ event: NostrEvent, cell: String) -> Bool {
        guard let identity = try? deriveIdentity?(cell) else { return false }
        return identity.publicKeyHex.lowercased() == event.pubkey.lowercased()
    }
}
