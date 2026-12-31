//
// BridgeCourierService.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import Foundation
import Tor
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Courier delivery over the internet bridge: sealed courier envelopes are
/// parked on relays as kind-1401 "drops" tagged with their rotating
/// recipient tag, so delivery stops requiring a physical courier to bump
/// into the recipient.
///
/// Three duties, all gated on the bridge toggle:
/// - Sender: when the message router seals mail for an unreachable peer, a
///   copy is published as a drop (queued until relays connect). The drop is
///   signed with a fresh throwaway key per publish — the envelope
///   authenticates its sender internally via Noise-X, and a stable publisher
///   key would leak courier traffic patterns to relays.
/// - Recipient: subscribes for its own tags of yesterday and today (UTC)
///   and opens matching drops directly.
/// - Gateway (bridge + gateway toggles): additionally watches the tags of
///   verified local mesh peers and hands matching drops to them as directed
///   courier packets, so mesh-only recipients are served too.
///
/// Privacy: a drop reveals to relays only that "someone" is messaging "some
/// 16-byte day-rotating tag". Only parties who already know the recipient's
/// Noise static key can compute the tag; the payload is an opaque Noise-X
/// seal. A relay can still relate tags that one connection shows it, so the
/// tags are split over connections (`DropWatch`): one UTC day per
/// connection, this device's own tag apart from its peers' tags, and drops
/// published where no tag was asked for. With Tor on, each of these
/// connections has its own circuit. With Tor off they share one IP address
/// and the relay can relate them again. Duplicate deliveries (drop +
/// physical courier + direct link) are absorbed downstream by message-ID
/// dedup.
@MainActor
final class BridgeCourierService {
    enum Limits {
        /// Drops waiting for relay connectivity (bounded, drop-oldest).
        static let maxPendingDrops = 20
        /// Republish cooldown for gateway-held envelopes.
        static let heldEnvelopePublishCooldown: TimeInterval = 30 * 60
        /// Local peers a gateway watches drops for (two day-tags each).
        static let maxWatchedPeers = 16
        /// Tag-set refresh cadence. The UTC day change has its own refresh.
        static let refreshIntervalSeconds: TimeInterval = 30 * 60
        /// A watch asks for the drops created since the start of its UTC day,
        /// less this slack for a publisher whose clock runs behind. Every
        /// device asks the same for the same day, so the value does not tell
        /// a relay which of its connections belong to one device (the time a
        /// subscription was opened would). With a day of slack, no watch asks
        /// for less than a subscription that looked back 24 hours from the
        /// moment it opened.
        static let watchSinceSlackSeconds: TimeInterval = CourierEnvelope.maxLifetimeSeconds
        /// How long the connections that published drops stay open after the
        /// last relay answer. It equals the relay manager's confirmed-send
        /// deadline, so a relay that was still connecting can take the drop.
        static let dropConnectionLingerSeconds: TimeInterval = 10
        /// How long those connections stay open after a publish that no
        /// relay accepted. A failed drop is published again by its owner: the
        /// message router sweeps its deposits every 120 seconds. When the
        /// failure was a relay that took too long to connect, the retry must
        /// find the connection open, or it would time out the same way.
        static let failedDropRetryWindowSeconds: TimeInterval = 150
        /// A held drop that no relay accepted is tried once more after this
        /// time, while the connections of the failed try are still open.
        static let heldDropRetrySeconds: TimeInterval = 60
        /// Minimum spacing for announce-driven refreshes.
        static let announceRefreshDebounceSeconds: TimeInterval = 60
        /// Encoded envelope cap for a drop (16 KiB ciphertext + TLV slack).
        static let maxDropEnvelopeBytes = 20 * 1024
        static let maxTrackedIDs = 512
        /// Coalescing window for dedup-record writes: a backlog re-fetch
        /// mutates the seen set once per event, and each snapshot save is a
        /// full JSON encode + atomic write on the main actor.
        static let dedupPersistCoalesceSeconds: TimeInterval = 1.0
    }

    /// Drops are published in this context. It carries no subscription.
    nonisolated static let isolationContext: TorURLSession.IsolationContext = .nostrCourier
    static let shared = BridgeCourierService()

    /// One relay subscription of the drop watch: the tags of one UTC day, for
    /// this device or for the local peers it watches for. Each watch has a
    /// relay connection of its own, so no connection shows a relay two
    /// day-tags of one identity, or this device's tag next to a peer's.
    ///
    /// The peers of one day share a watch. A watch per peer would be 34
    /// circuits and 136 sockets for 16 peers on four relays; this is four
    /// circuits and 16 sockets.
    struct DropWatch: Equatable {
        /// Names the watch inside the app, for example `own-20000`. A relay
        /// never sees it.
        let key: String
        /// The UTC day whose tags this watch asks for.
        let day: UInt32
        /// Random. Makes the subscription ID that the relay does see.
        let token: String
        let tagsHex: [String]

        /// The `since` of the subscription: see `Limits.watchSinceSlackSeconds`.
        var since: Date {
            Date(timeIntervalSince1970: TimeInterval(day) * 86_400 - Limits.watchSinceSlackSeconds)
        }
    }

    /// The Tor context of one watch.
    nonisolated static func watchIsolationContext(_ watchKey: String) -> TorURLSession.IsolationContext {
        .nostrGeo("courier-\(watchKey)")
    }

    /// The UTC days whose tags are watched: yesterday, because a drop lives
    /// for up to 24 hours, and today. Tomorrow is left out. A sender whose
    /// clock runs ahead of this device's may already seal with tomorrow's tag;
    /// that drop waits on the relay until this device's own day changes.
    nonisolated static func watchedDays(around date: Date) -> [UInt32] {
        let day = CourierEnvelope.epochDay(for: date)
        return day == 0 ? [day] : [day - 1, day]
    }

    /// Wires `BridgeCourierService` to `relayManager`: each watch subscribes
    /// in its own context, and drops are published in `.nostrCourier`, which
    /// carries no subscription. So throwaway kind-1401 courier drops and `#x`
    /// tag subscriptions never share sockets or Tor circuits with each other,
    /// with permanent account DMs or with geohash channels.
    ///
    /// Drops go to the default (DM) relays, not geo relays: sender and
    /// recipient share no cell. The confirmed path never falls back to the
    /// volatile relay queue.
    func bindRelayManager(
        _ relayManager: NostrRelayManager,
        subscriptionID: String = "courier-drops"
    ) {
        relaysConnected = { [weak relayManager] in
            relayManager?.isDMRelayConnected ?? false
        }
        publishEvent = { [weak relayManager] event, completion in
            guard let relayManager else {
                completion(false)
                return
            }
            relayManager.sendEventImmediately(
                event,
                isolationContext: Self.isolationContext,
                completion: completion
            )
        }
        closeDropConnections = { [weak relayManager] in
            guard let relayManager else { return }
            relayManager.disconnectIsolationContext(Self.isolationContext)
            // The next drops also start on a new circuit.
            relayManager.dependencies.rotateSessionForContext?(Self.isolationContext)
        }
        openSubscription = { [weak self, weak relayManager] watch in
            guard let relayManager else { return }
            let id = "\(subscriptionID)-\(watch.token)"
            relayManager.unsubscribe(id: id)
            relayManager.subscribe(
                filter: .courierDrops(recipientTagsHex: watch.tagsHex, since: watch.since),
                id: id,
                isolationContext: Self.watchIsolationContext(watch.key),
                handler: { [weak self] event in
                    self?.handleDropEvent(event)
                }
            )
        }
        closeSubscription = { [weak relayManager] watch in
            guard let relayManager else { return }
            relayManager.unsubscribe(id: "\(subscriptionID)-\(watch.token)")
            // The idle cleanup skips a pool that is not connected. Such a pool
            // would keep reconnecting for a day that nobody watches any more.
            relayManager.disconnectIsolationContext(Self.watchIsolationContext(watch.key))
        }
    }

    // MARK: Wiring (set once by the bootstrapper; fakes in tests)

    var bridgeEnabled: (@MainActor () -> Bool)?
    var relaysConnected: (@MainActor () -> Bool)?
    /// Publishes a signed drop event directly to connected default (DM)
    /// relays. Completion is true only after at least one relay explicitly
    /// accepts the event via NIP-01 `OK`; this must never mean "queued in RAM"
    /// or merely "written to a socket".
    var publishEvent: (@MainActor (NostrEvent, @escaping @MainActor (Bool) -> Void) -> Void)?
    /// (Re)opens the drop subscription of one watch.
    var openSubscription: (@MainActor (DropWatch) -> Void)?
    /// Closes the drop subscription of one watch, and its connections.
    var closeSubscription: (@MainActor (DropWatch) -> Void)?
    /// Closes the connections that published drops. Called when no publish is
    /// in flight any more, so that later drops use other connections and a
    /// relay cannot relate them to these.
    var closeDropConnections: (@MainActor () -> Void)?
    /// Our own Noise static public key.
    var myNoiseKey: (@MainActor () -> Data?)?
    /// Verified reachable local peers with known Noise keys.
    var localVerifiedPeers: (@MainActor () -> [(peerID: PeerID, noiseKey: Data)])?
    /// Seals content into a carry-only envelope for a recipient key.
    var sealEnvelope: (@MainActor (String, String, Data) -> CourierEnvelope?)?
    /// Opens a drop addressed to us. True means the inner envelope was
    /// delivered, deduplicated, or intentionally rejected after decryption;
    /// false leaves the relay event retryable after a transient crypto/key
    /// failure.
    var openEnvelope: (@MainActor (CourierEnvelope) -> Bool)?
    /// Hands a drop to a matching local peer as a directed courier packet.
    /// Returns true only when the transport accepted the packet onto a live
    /// physical link or its link-specific backpressure queue. Stale
    /// reachability and process-local directed spooling return false so the
    /// drop event stays retryable.
    var deliverToPeer: (@MainActor (CourierEnvelope, PeerID) -> Bool)?
    /// Held envelopes eligible for (re)publish, honoring the cooldown.
    var heldEnvelopes: (@MainActor (TimeInterval) -> [CourierEnvelope])?
    /// Commits a held envelope's cooldown after confirmed relay acceptance.
    var markHeldEnvelopePublished: (@MainActor (CourierEnvelope) -> Void)?
    /// Timer injection for tests; nil arms a real `Task`.
    var scheduleTimer: (@MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void)?

    // MARK: State

    private(set) var myTagsHex: Set<String> = []
    private(set) var watchedPeerTags: [(peerID: PeerID, tagsHex: Set<String>)] = []
    private(set) var pendingDrops: [(
        envelope: CourierEnvelope,
        dedupKey: String?,
        operationID: UUID?
    )] = []
    /// Opaque recipient/message keys already published as drops (sender-side
    /// dedup) and drop event IDs already handled (multi-relay dedup). Both
    /// persist across relaunches: relays hold drops for the full 24h NIP-40
    /// window and the persisted outbox keeps re-depositing, so in-memory-only
    /// dedup meant every relaunch republished the same message as a fresh drop
    /// and every gateway relaunch re-delivered the whole backlog
    /// (field-verified amplification storm). Entries age out with the 24h drop
    /// window.
    private var publishedDropKeys: ExpiringIDSet
    private var seenDropEventIDs: ExpiringIDSet
    /// The watches with an open subscription, by watch key.
    private var openWatches: [String: DropWatch] = [:]
    /// Publishes handed to a relay that have not reported back yet.
    private var dropPublishesInFlight = 0
    private var dropConnectionCloseGeneration: UInt64 = 0
    /// End of the retry window of the last failed publish.
    private var keepDropConnectionsUntil = Date.distantPast
    private var refreshTimerArmed = false
    private var announceRefreshTimerArmed = false
    private var lastAnnounceRefresh = Date.distantPast
    private struct ActiveDropOperation {
        let id: UUID
        let completion: @MainActor (Bool) -> Void
    }
    /// Sender operations queued locally or awaiting relay confirmation.
    /// The per-attempt ID prevents a stale pre-wipe callback from completing
    /// a newer attempt for the same recipient/message pair.
    private var activeDropOperations: [String: ActiveDropOperation] = [:]
    /// Held-envelope publishes have no sender message ID, but still need an
    /// in-flight identity: repeated refreshes inside the relay-OK wait window
    /// must not mint duplicate relay events for the same opaque envelope.
    private var heldDropOperations: [Data: UUID] = [:]
    /// Held envelopes whose publish failed and that wait for their one extra
    /// try. A timer is pending while this is not empty.
    private var heldDropRetryKeys: Set<Data> = []
    /// Deterministically invalid envelopes are suppressed for this process,
    /// but never persisted as if a relay accepted them. Bound and age them so
    /// rotating oversize IDs cannot grow process memory forever.
    private var rejectedDropKeys = ExpiringIDSet(
        capacity: Limits.maxTrackedIDs,
        lifetime: CourierEnvelope.maxLifetimeSeconds
    )

    private let now: () -> Date
    private let defaults: UserDefaults
    private nonisolated let notificationCenter: NotificationCenter
    private let dedupStore: BridgeDropDedupStore

    private var lastPersistenceEnabled: Bool
    private var dedupPersistScheduled = false
    private var dedupPersistTask: Task<Void, Never>?
    private nonisolated(unsafe) var notificationObservers: [NSObjectProtocol] = []

    private var canPersistDedupToDisk: Bool {
        PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
    }

    init(
        now: @escaping () -> Date = Date.init,
        dedupStore: BridgeDropDedupStore? = nil,
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default
    ) {
        self.now = now
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        let resolvedStore = dedupStore ?? BridgeDropDedupStore(
            persistsToDisk: !TestEnvironment.isRunningTests,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        self.dedupStore = resolvedStore
        let persistenceEnabled = PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
        self.lastPersistenceEnabled = persistenceEnabled
        let snapshot: BridgeDropDedupStore.Snapshot
        if persistenceEnabled {
            snapshot = resolvedStore.load()
        } else {
            resolvedStore.scrub()
            snapshot = BridgeDropDedupStore.Snapshot(publishedDropKeys: [:], seenDropEventIDs: [:])
        }
        let date = now()
        self.publishedDropKeys = ExpiringIDSet(
            capacity: Limits.maxTrackedIDs,
            lifetime: CourierEnvelope.maxLifetimeSeconds,
            entries: snapshot.publishedDropKeys,
            orderedKeys: snapshot.publishedDropOrder,
            now: date
        )
        self.seenDropEventIDs = ExpiringIDSet(
            capacity: Limits.maxTrackedIDs,
            lifetime: CourierEnvelope.maxLifetimeSeconds,
            entries: snapshot.seenDropEventIDs,
            orderedKeys: snapshot.seenDropOrder,
            now: date
        )
        // A coalesced dedup write scheduled just before a background kill
        // would be lost; flush when the app backgrounds or terminates.
        #if os(iOS)
        let flushNotifications = [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification]
        #else
        let flushNotifications = [NSApplication.willTerminateNotification]
        #endif
        for name in flushNotifications {
            let observer = notificationCenter.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self?.flushDedupSnapshot(synchronous: true) }
                } else {
                    Task { @MainActor [weak self] in self?.flushDedupSnapshot(synchronous: true) }
                }
            }
            notificationObservers.append(observer)
        }
        let privacyObserver = notificationCenter.addObserver(
            forName: PrivacyModeSettings.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handlePrivacyModeChanged() }
            } else {
                Task { @MainActor [weak self] in self?.handlePrivacyModeChanged() }
            }
        }
        notificationObservers.append(privacyObserver)
    }

    deinit {
        dedupPersistTask?.cancel()
        for observer in notificationObservers {
            notificationCenter.removeObserver(observer)
        }
    }

    private func cancelPendingDedupPersist() {
        dedupPersistTask?.cancel()
        dedupPersistTask = nil
        dedupPersistScheduled = false
    }

    private func handlePrivacyModeChanged() {
        let persistenceEnabled = canPersistDedupToDisk
        if !persistenceEnabled {
            cancelPendingDedupPersist()
            lastPersistenceEnabled = false
            dedupStore.scrub()
            return
        }
        guard persistenceEnabled != lastPersistenceEnabled else { return }
        lastPersistenceEnabled = true
        let currentDate = now()
        if !publishedDropKeys.liveSnapshot(now: currentDate).entries.isEmpty
            || !seenDropEventIDs.liveSnapshot(now: currentDate).entries.isEmpty {
            persistDedup()
        }
    }

    /// Schedules a coalesced write of the dedup record (see
    /// `Limits.dedupPersistCoalesceSeconds`); lifecycle notifications flush
    /// any scheduled write before a background kill could drop it.
    private func persistDedup() {
        guard canPersistDedupToDisk else {
            cancelPendingDedupPersist()
            return
        }
        guard !dedupPersistScheduled else { return }
        dedupPersistScheduled = true
        dedupPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Limits.dedupPersistCoalesceSeconds * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.dedupPersistScheduled = false
            self.dedupPersistTask = nil
            self.flushDedupSnapshot(synchronous: false)
        }
    }

    /// Writes the dedup record now. `publishedDropKeys` contains only drops
    /// a relay explicitly accepted; queued and in-flight keys
    /// live in `activeDropOperations` and are intentionally process-local.
    func flushDedupSnapshot(synchronous: Bool = true) {
        cancelPendingDedupPersist()
        guard canPersistDedupToDisk else {
            dedupStore.scrub()
            return
        }
        let currentDate = now()
        let published = publishedDropKeys.liveSnapshot(now: currentDate)
        let seen = seenDropEventIDs.liveSnapshot(now: currentDate)
        dedupStore.save(
            BridgeDropDedupStore.Snapshot(
                publishedDropKeys: published.entries,
                seenDropEventIDs: seen.entries,
                publishedDropOrder: published.orderedKeys,
                seenDropOrder: seen.orderedKeys
            ),
            synchronous: synchronous
        )
    }

    /// Panic wipe: forget queued drops, watched tags, and the persisted dedup record.
    func wipe() {
        cancelPendingDedupPersist()
        cancelActivePublishes()
        closeAllWatches()
        myTagsHex = []
        watchedPeerTags = []
        rejectedDropKeys = ExpiringIDSet(
            capacity: Limits.maxTrackedIDs,
            lifetime: CourierEnvelope.maxLifetimeSeconds
        )
        publishedDropKeys = ExpiringIDSet(capacity: Limits.maxTrackedIDs, lifetime: CourierEnvelope.maxLifetimeSeconds)
        seenDropEventIDs = ExpiringIDSet(capacity: Limits.maxTrackedIDs, lifetime: CourierEnvelope.maxLifetimeSeconds)
        dedupStore.wipe()
    }

    // MARK: - Sender role

    /// Stable, opaque sender-side dedup key. Recipient scope prevents one
    /// conversation's colliding message ID from suppressing another's drop,
    /// while hashing keeps recipient keys out of the persisted snapshot.
    private static func senderDropKey(
        messageID: String,
        recipientNoiseKey: Data
    ) -> String {
        var material = Data("bitchat-bridge-drop-dedup-v2".utf8)
        appendLengthPrefixed(Data(messageID.utf8), to: &material)
        appendLengthPrefixed(recipientNoiseKey, to: &material)
        return "v2:\(material.sha256Hex())"
    }

    private static func appendLengthPrefixed(_ value: Data, to output: inout Data) {
        let length = UInt32(value.count)
        output.append(UInt8((length >> 24) & 0xFF))
        output.append(UInt8((length >> 16) & 0xFF))
        output.append(UInt8((length >> 8) & 0xFF))
        output.append(UInt8(length & 0xFF))
        output.append(value)
    }

    /// Previous releases persisted raw message IDs without recipient scope.
    /// They remain conservative wildcards for their original 24-hour
    /// lifetime: assigning one to a recipient would be guesswork and could
    /// republish the original drop. New acceptances persist only v2 keys.
    private func wasPublished(
        legacyMessageID: String,
        dedupKey: String,
        now date: Date
    ) -> Bool {
        publishedDropKeys.contains(dedupKey, now: date)
            || publishedDropKeys.contains(legacyMessageID, now: date)
    }

    /// Parallel-deposit a sealed copy of an outbound private message as a
    /// relay drop. Called by the message router alongside physical courier
    /// deposits; idempotent per recipient/message pair. Completion becomes
    /// true only after a real relay acceptance arrives, which is when the
    /// router may show "carried".
    func depositDrop(
        content: String,
        messageID: String,
        recipientNoiseKey: Data,
        completion: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        guard bridgeEnabled?() ?? false else {
            completion(false)
            return
        }
        let date = now()
        let dedupKey = Self.senderDropKey(
            messageID: messageID,
            recipientNoiseKey: recipientNoiseKey
        )
        guard !wasPublished(
            legacyMessageID: messageID,
            dedupKey: dedupKey,
            now: date
        ),
              activeDropOperations[dedupKey] == nil,
              !rejectedDropKeys.contains(dedupKey, now: date) else {
            completion(false)
            return
        }
        guard let envelope = sealEnvelope?(content, messageID, recipientNoiseKey) else {
            completion(false)
            return
        }
        // An envelope that can't encode within the drop size caps fails the
        // same way on every attempt (size is a function of the content, not
        // of the sealing); suppress it in-memory so the retry sweep does not
        // churn, but never persist it as a published drop.
        guard let encoded = envelope.encode(), encoded.count <= Limits.maxDropEnvelopeBytes else {
            rejectedDropKeys.insert(dedupKey, now: date)
            completion(false)
            return
        }
        let operationID = UUID()
        activeDropOperations[dedupKey] = ActiveDropOperation(id: operationID, completion: completion)
        publishDrop(envelope, dedupKey: dedupKey, operationID: operationID)
    }

    /// Cancels a drop that still waits for a relay connection, without calling
    /// its completion. Returns `false` when no such drop waits here, for example
    /// because it was already handed to a relay.
    func cancelQueuedDrop(messageID: String, recipientNoiseKey: Data) -> Bool {
        let dedupKey = Self.senderDropKey(messageID: messageID, recipientNoiseKey: recipientNoiseKey)
        guard let index = pendingDrops.firstIndex(where: { $0.dedupKey == dedupKey }) else { return false }
        pendingDrops.remove(at: index)
        activeDropOperations.removeValue(forKey: dedupKey)
        return true
    }

    /// Publishes held envelopes (mail we carry for others) as drops,
    /// honoring the per-envelope cooldown. `failedKeys` limits the pass to
    /// envelopes that just failed. A failure in such a pass plans no further
    /// try: the next refresh offers the envelope again.
    func publishHeldEnvelopes(retrying failedKeys: Set<Data>? = nil) {
        guard bridgeEnabled?() ?? false, relaysConnected?() ?? false else { return }
        for envelope in heldEnvelopes?(Limits.heldEnvelopePublishCooldown) ?? [] {
            let key = envelope.ciphertext
            guard failedKeys?.contains(key) ?? true, heldDropOperations[key] == nil else { continue }
            let operationID = UUID()
            heldDropOperations[key] = operationID
            publishDrop(envelope) { [weak self] succeeded in
                guard let self, self.heldDropOperations[key] == operationID else { return }
                self.heldDropOperations.removeValue(forKey: key)
                if succeeded {
                    self.markHeldEnvelopePublished?(envelope)
                } else if failedKeys == nil {
                    self.retryHeldDropOnce(key)
                }
            }
        }
    }

    /// Plans one more publish of a held envelope. It only publishes, on the
    /// connections for drops. A full refresh could open a watch or send this
    /// device's own drops at the same moment, and a relay could relate them.
    private func retryHeldDropOnce(_ key: Data) {
        let timerPending = !heldDropRetryKeys.isEmpty
        heldDropRetryKeys.insert(key)
        guard !timerPending else { return }
        let fire: @MainActor () -> Void = { [weak self] in
            guard let self, !self.heldDropRetryKeys.isEmpty else { return }
            let failedKeys = self.heldDropRetryKeys
            self.heldDropRetryKeys.removeAll()
            self.publishHeldEnvelopes(retrying: failedKeys)
        }
        if let scheduleTimer {
            scheduleTimer(Limits.heldDropRetrySeconds, fire)
        } else {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(Limits.heldDropRetrySeconds * 1_000_000_000))
                fire()
            }
        }
    }

/// Publishes a drop, or queues it when relays are down. `dedupKey` is the
    /// opaque sender-side recipient/message key (nil for held/relayed
    /// envelopes we don't track); it rides the pending queue so an evicted or
    /// failed drop can release its in-flight slot. Completion reports actual
    /// NIP-01 relay acceptance.
    private func publishDrop(
        _ envelope: CourierEnvelope,
        dedupKey: String? = nil,
        operationID: UUID? = nil,
        untrackedCompletion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard let encoded = envelope.encode(),
              encoded.count <= Limits.maxDropEnvelopeBytes,
              !envelope.isExpired else {
            finishPublish(
                dedupKey: dedupKey,
                operationID: operationID,
                succeeded: false,
                untrackedCompletion: untrackedCompletion
            )
            return
        }
        guard relaysConnected?() ?? false else {
            // Held mail remains in CourierStore and has no sender operation to
            // recover after an in-memory queue loss. Leave its cooldown unset
            // and let the next connected refresh offer it again.
            guard dedupKey != nil else {
                untrackedCompletion?(false)
                return
            }
            pendingDrops.append((envelope, dedupKey, operationID))
            while pendingDrops.count > Limits.maxPendingDrops {
                let evicted = pendingDrops.removeFirst()
                finishPublish(
                    dedupKey: evicted.dedupKey,
                    operationID: evicted.operationID,
                    succeeded: false
                )
            }
            return
        }
        guard let identity = try? NostrIdentity.generate(),
              let event = try? NostrProtocol.createCourierDropEvent(
                envelope: encoded,
                recipientTagHex: envelope.recipientTag.hexEncodedString(),
                expiresAt: Date(timeIntervalSince1970: TimeInterval(envelope.expiry) / 1000),
                senderIdentity: identity
              ) else {
            SecureLogger.error("📦🌉 Failed to compose courier drop", category: .encryption)
            finishPublish(
                dedupKey: dedupKey,
                operationID: operationID,
                succeeded: false,
                untrackedCompletion: untrackedCompletion
            )
            return
        }
        guard let publishEvent else {
            SecureLogger.error("📦🌉 Courier drop publisher is not configured", category: .courier)
            finishPublish(
                dedupKey: dedupKey,
                operationID: operationID,
                succeeded: false,
                untrackedCompletion: untrackedCompletion
            )
            return
        }
        dropPublishesInFlight += 1
        publishEvent(event) { [weak self] succeeded in
            guard let self else { return }
            self.dropPublishReported(succeeded: succeeded)
            guard self.finishPublish(
                dedupKey: dedupKey,
                operationID: operationID,
                succeeded: succeeded,
                untrackedCompletion: untrackedCompletion
            ) else { return }
            if succeeded {
                SecureLogger.debug("📦🌉 Published courier drop for tag \(envelope.recipientTag.hexEncodedString().prefix(8))…", category: .courier)
            } else {
                SecureLogger.warning("📦🌉 No relay accepted courier drop", category: .courier)
            }
        }
    }

    @discardableResult
    private func finishPublish(
        dedupKey: String?,
        operationID: UUID?,
        succeeded: Bool,
        untrackedCompletion: (@MainActor (Bool) -> Void)? = nil
    ) -> Bool {
        guard let dedupKey else {
            untrackedCompletion?(succeeded)
            return true
        }
        // Missing/mismatched means this callback was duplicated, invalidated
        // by panic wipe, or belongs to an older attempt for the same key.
        guard let operationID,
              let operation = activeDropOperations[dedupKey],
              operation.id == operationID else { return false }
        activeDropOperations.removeValue(forKey: dedupKey)
        if succeeded {
            publishedDropKeys.insert(dedupKey, now: now())
            persistDedup()
        }
        operation.completion(succeeded)
        return true
    }

    /// Drops queued while relays were unreachable publish on reconnect.
    func flushPendingDrops() {
        guard bridgeEnabled?() ?? false, relaysConnected?() ?? false, !pendingDrops.isEmpty else { return }
        let queued = pendingDrops
        pendingDrops.removeAll()
        for item in queued {
            publishDrop(
                item.envelope,
                dedupKey: item.dedupKey,
                operationID: item.operationID
            )
        }
    }

    // MARK: - Subscription (recipient + gateway watch)

    /// Recomputes the watched tag set and (re)opens the subscription.
    /// Call on toggle changes, relay connectivity changes, and periodically
    /// (tags rotate daily); idempotent.
    func refresh() {
        armRefreshTimerIfNeeded()
        guard bridgeEnabled?() ?? false else {
            cancelActivePublishes()
            closeAllWatches()
            return
        }
        guard relaysConnected?() ?? false else {
            closeAllWatches()
            return
        }
        let days = Self.watchedDays(around: now())
        func tagHex(_ noiseKey: Data, _ day: UInt32) -> String {
            CourierEnvelope.recipientTag(noiseStaticKey: noiseKey, epochDay: day).hexEncodedString()
        }
        // One watch per UTC day, and this device's own tag apart from its
        // peers' tags: see `DropWatch`.
        var wanted: [String: (day: UInt32, tagsHex: Set<String>)] = [:]
        if let myKey = myNoiseKey?() {
            myTagsHex = Set(days.map { tagHex(myKey, $0) })
            for day in days {
                wanted["own-\(day)"] = (day, [tagHex(myKey, day)])
            }
        } else {
            myTagsHex = []
        }
        // While bridging with internet, every device watches drops for its
        // verified local peers — the single-switch analogue of gateway duty.
        let peers = (localVerifiedPeers?() ?? []).prefix(Limits.maxWatchedPeers)
        watchedPeerTags = peers.map { peer in
            (peer.peerID, Set(days.map { tagHex(peer.noiseKey, $0) }))
        }
        if !peers.isEmpty {
            for day in days {
                wanted["watch-\(day)"] = (day, Set(peers.map { tagHex($0.noiseKey, day) }))
            }
        }
        for key in openWatches.keys.sorted() where wanted[key] == nil {
            closeWatch(key)
        }
        guard !wanted.isEmpty else { return }
        // Resubscribe only when a watch's tags actually changed — refresh
        // fires on every verified announce (field logs showed the drop
        // subscription rebuilt every ~60s for an unchanged tag set).
        for (key, want) in wanted.sorted(by: { $0.key < $1.key }) {
            let tagsHex = want.tagsHex.sorted()
            guard openWatches[key]?.tagsHex != tagsHex else { continue }
            let watch = DropWatch(
                key: key,
                day: want.day,
                token: openWatches[key]?.token ?? String(UUID().uuidString.prefix(12)).lowercased(),
                tagsHex: tagsHex
            )
            openWatches[key] = watch
            openSubscription?(watch)
        }
        flushPendingDrops()
        publishHeldEnvelopes()
    }

    private func closeWatch(_ key: String) {
        guard let watch = openWatches.removeValue(forKey: key) else { return }
        closeSubscription?(watch)
    }

    private func closeAllWatches() {
        for key in openWatches.keys.sorted() {
            closeWatch(key)
        }
    }

    /// Announce-driven refresh, debounced — a newly verified peer should be
    /// watched promptly, but announce storms must not thrash subscriptions.
    /// Calls inside the window coalesce into one trailing refresh so peers
    /// learned after the leading edge are not omitted until the 30-minute
    /// periodic timer.
    func refreshAfterVerifiedAnnounce() {
        guard bridgeEnabled?() ?? false else { return }
        let date = now()
        let elapsed = date.timeIntervalSince(lastAnnounceRefresh)
        if elapsed >= Limits.announceRefreshDebounceSeconds {
            lastAnnounceRefresh = date
            refresh()
            return
        }

        guard !announceRefreshTimerArmed else { return }
        announceRefreshTimerArmed = true
        let delay = max(0, Limits.announceRefreshDebounceSeconds - elapsed)
        let fire: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.announceRefreshTimerArmed = false
            guard self.bridgeEnabled?() ?? false else { return }
            self.lastAnnounceRefresh = self.now()
            self.refresh()
        }
        if let scheduleTimer {
            scheduleTimer(delay, fire)
        } else {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                fire()
            }
        }
    }

    private func armRefreshTimerIfNeeded() {
        guard bridgeEnabled?() ?? false, !refreshTimerArmed else { return }
        refreshTimerArmed = true
        let fire: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.refreshTimerArmed = false
            self.refresh()
        }
        // The watched days change with the UTC day. Refresh one second into
        // the new day, so its tag is asked for at once: no "tomorrow" tag
        // covers the time until the next periodic refresh.
        let secondsIntoDay = now().timeIntervalSince1970.truncatingRemainder(dividingBy: 86_400)
        let delay = min(Limits.refreshIntervalSeconds, 86_400 - secondsIntoDay + 1)
        if let scheduleTimer {
            scheduleTimer(delay, fire)
        } else {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                fire()
            }
        }
    }

    /// One publish reported back. When none is in flight any more, the
    /// connections that published close after a short linger, or at the end
    /// of the retry window of a failed publish.
    private func dropPublishReported(succeeded: Bool) {
        dropPublishesInFlight = max(0, dropPublishesInFlight - 1)
        let date = now()
        if !succeeded {
            keepDropConnectionsUntil = max(
                keepDropConnectionsUntil,
                date.addingTimeInterval(Limits.failedDropRetryWindowSeconds)
            )
        }
        guard dropPublishesInFlight == 0, closeDropConnections != nil else { return }
        dropConnectionCloseGeneration &+= 1
        let generation = dropConnectionCloseGeneration
        let fire: @MainActor () -> Void = { [weak self] in
            guard let self,
                  self.dropConnectionCloseGeneration == generation,
                  self.dropPublishesInFlight == 0 else { return }
            self.closeDropConnections?()
        }
        let linger = max(Limits.dropConnectionLingerSeconds, keepDropConnectionsUntil.timeIntervalSince(date))
        if let scheduleTimer {
            scheduleTimer(linger, fire)
        } else {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(linger * 1_000_000_000))
                fire()
            }
        }
    }

    // MARK: - Inbound drops

    /// Entry point for every drop event the subscription delivers (the relay
    /// manager has already verified the event signature).
    func handleDropEvent(_ event: NostrEvent) {
        guard bridgeEnabled?() ?? false else { return }
        guard event.kind == NostrProtocol.EventKind.courierDrop.rawValue else { return }
        // A resubscribe can still deliver an event from the old watch set.
        // Do not durably consume it until it actually belongs to us/current
        // local peer and is opened or accepted for physical delivery.
        guard !seenDropEventIDs.contains(event.id, now: now()) else { return }
        guard let data = Data(base64Encoded: event.content),
              data.count <= Limits.maxDropEnvelopeBytes,
              let envelope = CourierEnvelope.decode(data),
              !envelope.isExpired else {
            return
        }
        let tagHex = envelope.recipientTag.hexEncodedString()
        // The envelope's own tag must match the event's filterable tag —
        // otherwise a mislabeled drop could ride a subscription it doesn't
        // belong to.
        guard event.tags.contains(where: { $0.count >= 2 && $0[0] == "x" && $0[1] == tagHex }) else { return }

        if myTagsHex.contains(tagHex) {
            SecureLogger.info("📦🌉 Courier drop for us arrived via bridge", category: .courier)
            if openEnvelope?(envelope) == true {
                seenDropEventIDs.insert(event.id, now: now())
                persistDedup()
            }
            return
        }
        if let match = watchedPeerTags.first(where: { $0.tagsHex.contains(tagHex) }) {
            SecureLogger.info("📦🌉 Courier drop fetched for local peer \(match.peerID.id.prefix(8))…", category: .courier)
            if deliverToPeer?(envelope, match.peerID) == true {
                seenDropEventIDs.insert(event.id, now: now())
                persistDedup()
            }
        }
    }

    // MARK: - Helpers

    /// Cancels queued and in-flight sender operations after bridge disable or
    /// panic wipe. Invalidate first, then resolve false so callback re-entry
    /// cannot be mistaken for an active operation; late relay callbacks no-op.
    private func cancelActivePublishes() {
        let invalidated = activeDropOperations.values.map(\.completion)
        pendingDrops.removeAll()
        activeDropOperations.removeAll()
        // Untracked held publishes are invalidated too. Their late relay
        // callbacks compare operation IDs and no-op after this reset.
        heldDropOperations.removeAll()
        heldDropRetryKeys.removeAll()
        // The lines below cancel the planned close, so close now. The close
        // reports the sends in flight, so it comes after the operations are
        // invalidated and before the count starts over.
        closeDropConnections?()
        // A panic wipe drops the relay manager's pending sends without a
        // callback, so the count of publishes in flight starts over.
        dropPublishesInFlight = 0
        dropConnectionCloseGeneration &+= 1
        keepDropConnectionsUntil = .distantPast
        invalidated.forEach { $0(false) }
    }

    #if DEBUG
    /// A fresh random Nostr identity for signing one drop. Delegates to the
    /// canonical generator (Schnorr key that can't fail validity) instead of
    /// hand-rolling SecRandom + retry.
    static func makeThrowawayIdentity() -> NostrIdentity? {
        try? NostrIdentity.generate()
    }
    #endif
}
