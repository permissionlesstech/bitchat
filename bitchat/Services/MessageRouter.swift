import BitLogger
import BitFoundation
import Foundation

/// Routes messages using available transports (Mesh, Nostr, etc.)
@MainActor
final class MessageRouter {
    typealias QueuedMessage = MessageOutboxStore.QueuedMessage

    private struct PeerMessageKey: Hashable {
        let peerID: PeerID
        let messageID: String
    }

    private let routes: MessageRoutes
    private let favorites: FavoriteNotificationQueue
    var nostrTransport: NostrTransport? { routes.nostrTransport }
    private let now: () -> Date
    private let courierDirectory: CourierDirectory
    private let outboxStore: MessageOutboxStore?
    private let connectedTransportFailoverDelaySeconds: TimeInterval
    private let nostrCourierFallbackDelaySeconds: TimeInterval

    /// Invoked whenever a retained private message is dropped without a
    /// delivery ack (attempt cap, TTL expiry, or per-peer overflow eviction)
    /// so the UI can surface the failure instead of leaving the message in a
    /// stale "sending/sent" state forever.
    var onMessageDropped: ((_ messageID: String, _ peerID: PeerID) -> Void)?

    /// Invoked when a message with no reachable transport was handed to at
    /// least one courier (a connected peer who will physically carry the
    /// sealed envelope). Delivery stays best-effort: the outbox retains the
    /// message until an ack arrives.
    var onMessageCarried: ((_ messageID: String, _ peerID: PeerID) -> Void)?

    /// Invoked when a previously queued or failed-over private message is
    /// handed to a live transport (or accepted by a bridge drop relay), so the
    /// UI can advance `.sending`/`.carried` → `.sent` without ever downgrading
    /// confirmed receipts (`.delivered`/`.read`).
    var onMessageSent: ((_ messageID: String, _ peerID: PeerID) -> Void)?

    /// Parallel deposit into the internet bridge: park a sealed copy on
    /// relays as a courier drop, so delivery stops requiring a physical
    /// courier encounter. No-op unless the bridge is enabled. Runs alongside
    /// (not instead of) mesh couriers; receivers dedup by message ID.
    /// Completion is true only after at least one default relay explicitly
    /// accepts the event; the router then advances `.sending`/`.carried` → `.sent`
    /// rather than falsely claiming a physical friend is carrying it.
    var bridgeCourierDeposit: ((
        _ content: String,
        _ messageID: String,
        _ recipientNoiseKey: Data,
        _ completion: @escaping @MainActor (Bool) -> Void
    ) -> Void)?

    /// Cancels a bridge deposit that no relay has received yet. Returns `false`
    /// when it is too late for that; the deposit's completion then follows.
    var cancelQueuedBridgeDeposit: ((_ messageID: String, _ recipientNoiseKey: Data) -> Bool)?

    /// Re-attempts courier deposits (both internet bridge drops and already-connected
    /// physical BLE couriers) for retained messages whose recipient no transport can
    /// promptly reach anymore. Covers sends that raced the BLE reachability
    /// retention window: a peer stays "reachable" for a minute after its radio
    /// disappears, so the original send trusted the mesh and skipped courier
    /// deposits — and an already-connected courier never fires a new connect event.
    /// Messages already accepted by the recipient's current Nostr relay route are
    /// skipped so transient relay disconnects never fall back to couriers or flip
    /// their UI back to "carried".
    /// Safe to call often: both bridge drops and `depositedCourierKeys` dedup.
    func retryBridgeCourierDeposits() {
        let hasCourierTransports = routes.transports.contains { $0 is MeshCourierTransporting }
        guard bridgeCourierDeposit != nil || hasCourierTransports else { return }
        for transport in routes.transports {
            (transport as? MeshCourierTransporting)?.flushCarriedCourierEnvelopesToExternalRadio()
        }
        let currentDate = now()
        var depositedAny = false
        for (peerID, queue) in outbox.snapshot {
            guard courierDirectory.noiseKey(peerID) != nil else { continue }
            guard routes.promptTransport(for: peerID) == nil else { continue }
            for message in queue
            where currentDate.timeIntervalSince(message.timestamp) <= Self.messageTTLSeconds
                && PrivateMessagePacket.contentFitsOnWire(message.content)
                && !routes.isAcceptedByCurrentNostrRoute(message, for: peerID)
                && !shouldDeferCourierFallback(for: message, peerID: peerID, now: currentDate) {
                if attemptCourierDeposit(messageID: message.messageID, for: peerID, persist: false) {
                    depositedAny = true
                }
            }
        }
        if depositedAny {
            persistOutbox()
        }
    }

    /// Arms the periodic sweep behind `retryBridgeCourierDeposits`. Called
    /// once by the bootstrapper after the deposit closure is wired; separate
    /// from init so tests drive the retry directly.
    func startBridgeDepositSweep(interval: TimeInterval = 120) {
        bridgeSweepTask?.cancel()
        bridgeSweepTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled else { break }
                // Expire stale outbox entries in-session too — otherwise a DM
                // to a peer that never reconnects sits on "sending" until the
                // next relaunch instead of surfacing as failed.
                self?.cleanupExpiredMessages()
                self?.retryBridgeCourierDeposits()
                self?.retryUnconfirmedNostrMessages()
            }
        }
    }

    private var bridgeSweepTask: Task<Void, Never>?
    private var nostrRetryTask: Task<Void, Never>?
    /// Acknowledgment, eviction and wipe retire all transport state together.
    private var attempts: [PeerMessageKey: PrivateDeliveryAttempt] = [:]

    /// Returns `true` when the target peer or Nostr recipient is blocked and
    /// must not receive favorite control signals (to prevent liveness leaks).
    var isFavoriteRecipientBlocked: ((_ peerID: PeerID, _ nostrNpub: String?) -> Bool)? {
        get { favorites.isRecipientBlocked }
        set { favorites.isRecipientBlocked = newValue }
    }
    /// Returns `true` when the user blocked this peer. A queued DM must then
    /// not be sent, just as the composer refuses a new one.
    var isRecipientBlocked: (@MainActor (PeerID) -> Bool)?
    /// Returns `true` when Nostr DM delivery and retries are currently allowed
    /// by app/privacy activation and panic-recovery state.
    var isNostrDeliveryAllowed: (@MainActor () -> Bool)? {
        get { routes.isNostrDeliveryAllowed }
        set { routes.isNostrDeliveryAllowed = newValue }
    }
    /// Per-conversation persistence predicate. When `false` (e.g., `.ephemeral`
    /// RAM-only chat), queued messages stay in RAM and are excluded from disk persistence.
    var shouldPersistOutboxForPeer: (@MainActor (PeerID) -> Bool)?
    /// Queued messages that a save has once found under a RAM-only chat. They
    /// stay out of the file for as long as they are queued, because a chat
    /// that moves to another peer ID takes its timer along and leaves its
    /// queue here under the old one.
    private var memoryOnlyMessages: Set<PeerMessageKey> = []

    private nonisolated(unsafe) var favoritesObserver: NSObjectProtocol?

    private var outbox: PrivateMessageOutbox

    // Outbox limits to prevent unbounded memory growth
    private static let messageTTLSeconds = PrivateMessageRetention.lifetime
    // Bound actual sends that never receive an ack, whether they used weak
    // reachability or an apparently secure session that keeps being replaced.
    // Connected pre-handshake sends are transport-owned and do not burn this
    // cap because BLE queues/drains them itself.
    private static let maxSendAttempts = 8
    // Redundant couriers improve delivery odds; receivers dedup by message ID.
    private static let maxCouriersPerMessage = 3
    static let defaultConnectedTransportFailoverDelaySeconds: TimeInterval = 4.0
    /// Grace window while Nostr DM relays are waking up/reconnecting (e.g. on
    /// foreground resume behind Tor) before handing a Nostr-routable DM to
    /// nearby physical BLE couriers. Truly offline devices (`isNostrDeliveryAllowed
    /// == false`) skip this delay and fall back to physical couriers immediately.
    static let defaultNostrCourierFallbackDelaySeconds: TimeInterval = 60.0

    init(
        transports: [Transport],
        now: @escaping () -> Date = Date.init,
        courierDirectory: CourierDirectory? = nil,
        outboxStore: MessageOutboxStore? = nil,
        connectedTransportFailoverDelaySeconds: TimeInterval = MessageRouter.defaultConnectedTransportFailoverDelaySeconds,
        nostrCourierFallbackDelaySeconds: TimeInterval = MessageRouter.defaultNostrCourierFallbackDelaySeconds
    ) {
        let routes = MessageRoutes(transports: transports)
        self.routes = routes
        self.favorites = FavoriteNotificationQueue(routes: routes)
        self.now = now
        self.courierDirectory = courierDirectory ?? .favoritesBacked()
        self.outboxStore = outboxStore
        self.connectedTransportFailoverDelaySeconds = max(0, connectedTransportFailoverDelaySeconds)
        self.nostrCourierFallbackDelaySeconds = max(0, nostrCourierFallbackDelaySeconds)
        self.outbox = PrivateMessageOutbox(outboxStore?.load() ?? [:])
        outboxStore?.setRecoveryHandler { [weak self] recovered in
            self?.mergeRecoveredOutbox(recovered)
        }

        // Observe favorites changes to learn Nostr mapping and flush queued messages
        favoritesObserver = NotificationCenter.default.addObserver(
            forName: .favoriteStatusChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self = self else { return }
            if let data = FavoritesPersistenceService.peerPublicKey(from: note) {
                let peerID = PeerID(publicKey: data)
                Task { @MainActor in
                    self.flushOutbox(for: peerID)
                }
            }
        }
    }

    deinit {
        bridgeSweepTask?.cancel()
        nostrRetryTask?.cancel()
        for attempt in attempts.values {
            attempt.failover?.cancel()
            attempt.nostrCourierFallback?.cancel()
        }
        if let favoritesObserver {
            NotificationCenter.default.removeObserver(favoritesObserver)
        }
    }

    // MARK: - Message Sending

    func sendPrivate(_ content: String, to peerID: PeerID, recipientNickname: String, messageID: String) {
        let message = QueuedMessage(
            content: content,
            nickname: recipientNickname,
            messageID: messageID,
            timestamp: now(),
            sendAttempts: 1
        )

        if let transport = routes.connectedTransport(for: peerID, content: content), transport.canDeliverSecurely(to: peerID) {
            // Even an established Noise session can be stale after the peer
            // restarts or replaces its app. Persist before handing the packet
            // to the transport so a fast ack cannot race ahead of retention,
            // then keep the copy until a delivery/read ack clears it. A
            // replacement handshake will retry this same message ID, which
            // receivers deduplicate.
            enqueue(message, for: peerID)
            SecureLogger.info("Routing PM via \(type(of: transport)) (connected) to \(peerID.id.prefix(8))… id=\(messageID.prefix(8))…", category: .routing)
            transmit(message, for: peerID, using: transport, to: peerID)
            scheduleConnectedFailoverIfNeeded(messageID: messageID, for: peerID, excluding: transport)
            return
        }

        if let transport = routes.connectedTransport(for: peerID, content: content) {
            // "Connected" without an established secure session is forgeable:
            // link bindings heal on signature-verified "direct" announces, but
            // directness rides on the unsigned TTL, so a replayed announce can
            // bind an absent peer's ID to the replayer's link — where the send
            // stalls on a handshake the replayer can never complete. Send now
            // (a genuine link finishes the handshake and delivers), but retain
            // a copy and hand a sealed copy to couriers so nothing is silently
            // lost; receivers dedup resends by message ID.
            //
            // Deliberate metadata tradeoff: every pre-handshake first DM to a
            // connected peer hands nearby verified peers a sealed copy, so
            // they learn a DM to this recipient exists (never its content —
            // the envelope is opaque). Accepted for delivery robustness; the
            // deposit is cleared on ack. Don't "optimize" the courier call
            // away.
            SecureLogger.info("Routing PM via \(type(of: transport)) (connected, no secure session) to \(peerID.id.prefix(8))… id=\(messageID.prefix(8))…", category: .routing)
            enqueue(message, for: peerID)
            transmit(message, for: peerID, using: transport, to: peerID)
            attemptCourierDeposit(messageID: messageID, for: peerID)
            scheduleConnectedFailoverIfNeeded(messageID: messageID, for: peerID, excluding: transport)
            return
        }

        if let transport = routes.promptTransport(for: peerID, content: content) {
            // Reachable without a direct connection: mesh first. Send over the
            // first prompt transport only (the mesh comes before Nostr) and arm
            // the same unacked failover as a connected send. A live multi-hop
            // peer acks in time; a peer that left the BLE retention window
            // does not, and the failover moves the same message ID to live
            // Nostr. Relays see the DM only when the mesh did not deliver it.
            enqueue(message, for: peerID)
            SecureLogger.info("Routing PM via \(type(of: transport)) (reachable/prompt) to \(peerID.id.prefix(8))… id=\(messageID.prefix(8))…", category: .routing)
            transmit(message, for: peerID, using: transport, to: peerID)
            scheduleConnectedFailoverIfNeeded(messageID: messageID, for: peerID, excluding: transport)
            return
        }

        if let transport = routes.reachableTransport(for: peerID, content: content) {
            // Reachable without prompt delivery means the send only joins a
            // transport queue (or waits for Nostr/Tor relays to reconnect).
            // Keep `sendAttempts = 0` so offline sends never burn the retry
            // budget before relays reconnect, and hand off to the transport.
            // When the peer has an allowed Nostr route, defer physical BLE
            // courier fallback for `nostrCourierFallbackDelaySeconds` so a
            // brief foreground relay wakeup stays in `.sending` ("Queued for
            // Nostr relay") instead of flashing "Carried by a friend".
            var unsent = message
            unsent.sendAttempts = 0
            enqueue(unsent, for: peerID)
            SecureLogger.info("Routing PM via \(type(of: transport)) (reachable, not prompt) to \(peerID.id.prefix(8))… id=\(messageID.prefix(8))…", category: .routing)
            transmit(message, for: peerID, using: transport, to: peerID)
            if shouldDeferCourierFallback(for: unsent, peerID: peerID, now: unsent.timestamp) {
                scheduleNostrCourierFallbackIfNeeded(messageID: messageID, for: peerID)
            } else {
                attemptCourierDeposit(messageID: messageID, for: peerID)
            }
        } else {
            var unsent = message
            unsent.sendAttempts = 0
            enqueue(unsent, for: peerID)
            SecureLogger.info("Queued PM for \(peerID.id.prefix(8))… (no reachable transport) id=\(messageID.prefix(8))… queue=\(outbox.snapshot[peerID]?.count ?? 0)", category: .routing)
            attemptCourierDeposit(messageID: messageID, for: peerID)
        }
    }

    // MARK: - Couriers

    /// Last resort when no transport can deliver promptly — the peer is
    /// unreachable, or only reachable through a send queue waiting on
    /// internet: seal the message to their known static key and hand it to
    /// connected couriers who may physically encounter them. Mutual favorites
    /// are preferred; signature-verified strangers fill remaining slots so a
    /// crowd without favorites can still carry mail (envelopes are opaque
    /// either way). The queued copy stays retained, so direct delivery still
    /// wins if the peer reappears first (receivers dedup by message ID).
    @discardableResult
    private func attemptCourierDeposit(messageID: String, for peerID: PeerID, persist: Bool = true) -> Bool {
        // Only a DM with an open relay answer can still be here after a block.
        guard isRecipientBlocked?(peerID) != true,
              let recipientKey = courierDirectory.noiseKey(peerID),
              let entry = outbox.message(messageID, for: peerID),
              PrivateMessagePacket.contentFitsOnWire(entry.content) else { return false }
        // The bridge drop needs no connected courier — only the recipient
        // key — so it runs before the courier-slot bookkeeping.
        requestBridgeCourierDeposit(entry, for: peerID, recipientKey: recipientKey)
        let remainingSlots = Self.maxCouriersPerMessage - entry.depositedCourierKeys.count
        var depositedToCourier = false
        if remainingSlots > 0 {
            for transport in routes.transports {
                guard let courierTransport = transport as? MeshCourierTransporting else { continue }
                let couriers = courierDirectory.eligibleCouriers(
                    on: transport,
                    recipientKey: recipientKey,
                    excluding: entry.depositedCourierKeys,
                    limit: remainingSlots
                )
                guard !couriers.isEmpty else { continue }
                if courierTransport.sendCourierMessage(entry.content, messageID: messageID, recipientNoiseKey: recipientKey, via: couriers.map(\.peerID)) {
                    SecureLogger.info("📦 PM \(messageID.prefix(8))… handed to \(couriers.count) courier(s) for \(peerID.id.prefix(8))…", category: .routing)
                    recordCourierDeposit(messageID: messageID, for: peerID, courierKeys: couriers.map(\.noiseKey), persist: persist)
                    onMessageCarried?(messageID, peerID)
                    depositedToCourier = true
                    break
                }
            }
        }

        let attemptKey = PeerMessageKey(peerID: peerID, messageID: messageID)
        if let token = attempts[attemptKey, default: .init()].beginExternalRadioBridge() {
            var acceptedByRadio = false
            for transport in routes.transports {
                guard let courierTransport = transport as? MeshCourierTransporting else { continue }
                if courierTransport.bridgeCourierMessageOverExternalRadio(
                    entry.content,
                    messageID: messageID,
                    recipientNoiseKey: recipientKey,
                    // A delivery, a clear or a block ends the attempt.
                    isWithdrawn: { [weak self] in
                        self?.attempts[attemptKey]?.isWaitingForExternalRadio(token) != true
                    },
                    onCompletion: { [weak self] transmitted in
                        guard let self,
                              self.attempts[attemptKey]?.finishExternalRadioBridge(token, transmitted: transmitted) == true else {
                            return
                        }
                        guard transmitted,
                              let current = self.outbox.message(messageID, for: peerID),
                              current.depositedCourierKeys.isEmpty else {
                            return
                        }
                        self.onMessageCarried?(messageID, peerID)
                    }
                ) {
                    acceptedByRadio = true
                    break
                }
            }
            if !acceptedByRadio {
                _ = attempts[attemptKey]?.finishExternalRadioBridge(token, transmitted: false)
            }
        }
        return depositedToCourier
    }

    /// A courier candidate just connected: hand them any queued mail they are
    /// not already carrying. This is what turns couriering from "a favorite
    /// happened to be around at send time" into eventual spread — deposits
    /// retry as eligible peers appear, until each message rides with
    /// `maxCouriersPerMessage` distinct couriers or expires.
    func courierBecameAvailable(_ peerID: PeerID) {
        for transport in routes.transports {
            guard let courierTransport = transport as? MeshCourierTransporting else { continue }
            guard transport.isPeerConnected(peerID),
                  let snapshot = transport.currentPeerSnapshots().first(where: { $0.peerID == peerID && $0.isConnected }),
                  let courierKey = snapshot.noisePublicKey,
                  courierDirectory.isTrustedCourier(courierKey) || snapshot.isVerified else { continue }

            let currentDate = now()
            var depositedAny = false
            for (recipient, queue) in outbox.snapshot {
                // Mail *to* this peer flushes directly on connect, and mail
                // whose recipient already has a prompt route (e.g. live Nostr
                // relays or reachable mesh) does not need physical couriers.
                guard recipient != peerID,
                      routes.promptTransport(for: recipient) == nil,
                      let recipientKey = courierDirectory.noiseKey(recipient),
                      recipientKey != courierKey else { continue }
                for message in queue {
                    guard PrivateMessagePacket.contentFitsOnWire(message.content),
                          !routes.isAcceptedByCurrentNostrRoute(message, for: recipient),
                          !shouldDeferCourierFallback(for: message, peerID: recipient, now: currentDate),
                          message.depositedCourierKeys.count < Self.maxCouriersPerMessage,
                          !message.depositedCourierKeys.contains(courierKey),
                          currentDate.timeIntervalSince(message.timestamp) <= Self.messageTTLSeconds else { continue }
                    if courierTransport.sendCourierMessage(message.content, messageID: message.messageID, recipientNoiseKey: recipientKey, via: [peerID]) {
                        SecureLogger.debug("📦 Deposit retry: PM \(message.messageID.prefix(8))… handed to \(peerID.id.prefix(8))… for \(recipient.id.prefix(8))…", category: .routing)
                        recordCourierDeposit(messageID: message.messageID, for: recipient, courierKeys: [courierKey], persist: false)
                        depositedAny = true
                        onMessageCarried?(message.messageID, recipient)
                    }
                }
            }
            if depositedAny {
                persistOutbox()
            }
            return
        }
    }

    private func shouldDeferCourierFallback(
        for message: QueuedMessage,
        peerID: PeerID,
        now currentDate: Date
    ) -> Bool {
        guard nostrCourierFallbackDelaySeconds > 0,
              routes.hasAllowedNostrRoute(for: peerID, content: message.content) else {
            return false
        }
        return currentDate.timeIntervalSince(message.timestamp) < nostrCourierFallbackDelaySeconds
    }

    /// Arms a delayed physical BLE courier fallback for a Nostr-routable DM
    /// sent while DM relays are still reconnecting. Cancelled as soon as Nostr
    /// accepts the message (NIP-01 `OK`), direct delivery succeeds, or the
    /// message is cleared; fires only if relays stay down past the grace window
    /// (e.g. captive portal / blocked internet).
    private func scheduleNostrCourierFallbackIfNeeded(messageID: String, for peerID: PeerID) {
        let key = PeerMessageKey(peerID: peerID, messageID: messageID)
        attempts[key]?.cancelNostrCourierFallback()
        guard nostrCourierFallbackDelaySeconds > 0,
              let entry = outbox.message(messageID, for: peerID),
              PrivateMessagePacket.contentFitsOnWire(entry.content),
              courierDirectory.noiseKey(peerID) != nil,
              routes.transports.contains(where: { $0 is MeshCourierTransporting }) else {
            return
        }
        let delayNs = UInt64(nostrCourierFallbackDelaySeconds * 1_000_000_000)
        attempts[key, default: .init()].nostrCourierFallback = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self else { return }
            self.attempts[key]?.nostrCourierFallback = nil
            guard let current = self.outbox.message(messageID, for: peerID),
                  self.routes.promptTransport(for: peerID, content: current.content) == nil,
                  !self.routes.isAcceptedByCurrentNostrRoute(current, for: peerID) else {
                return
            }
            _ = self.attemptCourierDeposit(messageID: messageID, for: peerID)
        }
    }

    private func requestBridgeCourierDeposit(
        _ message: QueuedMessage,
        for peerID: PeerID,
        recipientKey: Data
    ) {
        guard routes.isNostrDeliveryAllowed?() ?? true else { return }
        // Kind-1401 bridge drops target the exact same default DM relays as
        // direct NIP-17 DMs. When the peer already has an allowed direct Nostr
        // route, direct NIP-17 delivery supersedes a redundant bridge drop.
        guard !routes.hasAllowedNostrRoute(for: peerID, content: message.content) else { return }
        let inFlightKey = PeerMessageKey(peerID: peerID, messageID: message.messageID)
        guard !message.bridgeAccepted, let bridgeCourierDeposit,
              let token = attempts[inFlightKey, default: .init()].beginBridgeDeposit(to: recipientKey) else { return }
        bridgeCourierDeposit(message.content, message.messageID, recipientKey) { [weak self] succeeded in
            guard let self, self.attempts[inFlightKey]?.finishBridgeDeposit(token) == true else { return }
            // The user may have blocked the peer while the relay answer was open.
            defer { self.dropMessagesToBlockedPeers() }
            // A direct delivery may have cleared the outbox while the relay
            // confirmation was in flight; do not regress its UI state.
            // A relay-accepted drop traveled over the internet, not with a
            // physical friend, so promote `.sending`/`.carried` → `.sent`.
            guard succeeded, self.outbox.update(message.messageID, for: peerID, {
                $0.bridgeAccepted = true
            }) else { return }
            self.persistOutbox()
            self.onMessageSent?(message.messageID, peerID)
        }
    }

    private func recordCourierDeposit(messageID: String, for peerID: PeerID, courierKeys: [Data], persist: Bool = true) {
        let recorded = outbox.update(messageID, for: peerID) { $0.depositedCourierKeys.formUnion(courierKeys) }
        if recorded && persist { persistOutbox() }
    }

    // MARK: - Outbox Management

    /// A locally trusted delivery transition confirms receipt; stop retaining
    /// every copy of the message. Authenticated remote receipts must use the
    /// peer-bound overload below instead.
    func markDelivered(_ messageID: String) {
        _ = clearRetainedMessage(messageID, for: nil)
    }

    /// Stops retaining a message only for the authenticated conversation
    /// aliases that produced the accepted receipt. A peer that learns another
    /// conversation's message ID cannot use it to clear that conversation's
    /// retry state.
    func markDelivered(_ messageID: String, from peerIDs: Set<PeerID>) {
        guard !peerIDs.isEmpty else { return }
        _ = clearRetainedMessage(messageID, for: peerIDs)
    }

    /// A delivery or read ack authenticated to one account confirms receipt
    /// only for that account's transport aliases. A colliding message ID
    /// queued for another peer must remain retained.
    @discardableResult
    func markDelivered(_ messageID: String, for peerAliases: [PeerID]) -> Bool {
        let peerIDs = Set(peerAliases)
        guard !peerIDs.isEmpty else { return false }
        return clearRetainedMessage(messageID, for: peerIDs)
    }

    /// Batch version of `markDelivered(_:for:)` for conversation deletion so
    /// clearing hundreds of messages triggers at most one outbox seal/write.
    @discardableResult
    func markDelivered(_ messageIDs: [String], for peerAliases: [PeerID]) -> Bool {
        let peerIDs = Set(peerAliases)
        guard !messageIDs.isEmpty, !peerIDs.isEmpty else { return false }
        var clearedAny = false
        var needsPersist = false
        let hasDeferred = outboxStore?.hasDeferredDiskState ?? false
        for messageID in messageIDs {
            var cleared = false
            for peerID in peerIDs {
                guard outbox.remove(messageID, for: peerID) else { continue }
                cancelPendingHandoff(messageID, for: peerID)
                cleared = true
            }
            for peerID in peerIDs {
                retireAttempts(messageID, for: peerID)
            }
            if cleared {
                clearedAny = true
            }
            if cleared || hasDeferred {
                outboxStore?.recordRemoval(messageID: messageID, for: peerIDs)
                needsPersist = true
            }
        }
        if needsPersist {
            persistOutbox()
        }
        return clearedAny
    }

    private func cancelPendingHandoff(_ messageID: String, for peerID: PeerID) {
        for case let transport as PendingPrivateMessageTransport in routes.transports {
            transport.cancelPendingPrivateMessage(messageID, for: peerID)
        }
    }

    /// Retire the timers, callbacks and queued bridge copy for exactly one
    /// peer's message.
    private func retireAttempts(_ messageID: String, for peerID: PeerID) {
        let key = PeerMessageKey(peerID: peerID, messageID: messageID)
        _ = cancelQueuedBridgeCopy(key)
        if var attempt = attempts.removeValue(forKey: key) {
            attempt.cancelTimers()
        }
    }

    /// Returns `false` when a relay already has the bridge copy and its answer
    /// is still open.
    private func cancelQueuedBridgeCopy(_ key: PeerMessageKey) -> Bool {
        guard let recipientKey = attempts[key]?.bridgeRecipientKey else { return true }
        guard cancelQueuedBridgeDeposit?(key.messageID, recipientKey) == true else { return false }
        attempts[key]?.cancelBridgeDeposit()
        return true
    }

    private func clearRetainedMessage(_ messageID: String, for peerIDs: Set<PeerID>?) -> Bool {
        let targetPeers = peerIDs.map(Array.init) ?? Array(outbox.snapshot.keys)
        var cleared = false
        for peerID in targetPeers {
            guard outbox.remove(messageID, for: peerID) else { continue }
            cancelPendingHandoff(messageID, for: peerID)
            cleared = true
        }
        if let peerIDs {
            for peerID in peerIDs {
                retireAttempts(messageID, for: peerID)
            }
        } else {
            for key in attempts.keys.filter({ $0.messageID == messageID }) {
                retireAttempts(messageID, for: key.peerID)
            }
        }
        // Preserve the ack when protected data hides the durable queue during
        // a cold launch, but skip rewriting disk when nothing changed.
        if cleared || (outboxStore?.hasDeferredDiskState ?? false) {
            if let peerIDs {
                outboxStore?.recordRemoval(messageID: messageID, for: peerIDs)
            } else {
                outboxStore?.recordRemoval(messageID: messageID)
            }
            persistOutbox()
        }
        return cleared
    }

    private func enqueue(_ message: QueuedMessage, for peerID: PeerID) {
        if let previous = outbox.message(message.messageID, for: peerID) {
            cancelPendingHandoff(message.messageID, for: peerID)
            if previous.content != message.content { retireAttempts(message.messageID, for: peerID) }
        }
        if let evicted = outbox.enqueue(message, for: peerID) {
            SecureLogger.warning("📤 Outbox overflow for \(peerID.id.prefix(8))… - evicted oldest message: \(evicted.messageID.prefix(8))…", category: .routing)
            finishDrops([(peerID, evicted)])
        }
        persistOutbox()
    }

    private func finishDrops(_ removed: [(PeerID, QueuedMessage)]) {
        // A drop callback can synchronously retry another message in this batch.
        // Retire the old attempts first and never fail a replacement.
        for (peerID, message) in removed {
            cancelPendingHandoff(message.messageID, for: peerID)
            retireAttempts(message.messageID, for: peerID)
        }
        for (peerID, message) in removed {
            // Expiring an optional mesh retry after relay acceptance cannot
            // establish that delivery failed.
            guard !message.bridgeAccepted, message.acceptedNostrRecipientNpub == nil,
                  outbox.message(message.messageID, for: peerID) == nil else { continue }
            onMessageDropped?(message.messageID, peerID)
        }
    }

    /// Removes every queued DM to a blocked peer, so a later unblock does not
    /// send it. A DM that waits for a relay `OK` stays until the answer,
    /// because only the answer tells if the relay published it.
    func dropMessagesToBlockedPeers() {
        guard let isRecipientBlocked else { return }
        for (peerID, queue) in outbox.snapshot where isRecipientBlocked(peerID) {
            let dropped = queue.filter { message in
                let key = PeerMessageKey(peerID: peerID, messageID: message.messageID)
                attempts[key]?.cancelExternalRadioBridge()
                return cancelQueuedBridgeCopy(key) && attempts[key]?.isPublishing != true
            }
            markDelivered(dropped.map(\.messageID), for: [peerID])
            finishDrops(dropped.map { (peerID, $0) })
        }
    }

    func refreshOutboxPersistence() {
        persistOutbox()
    }

    private func persistOutbox() {
        guard let outboxStore else { return }
        guard let predicate = shouldPersistOutboxForPeer else {
            outboxStore.save(outbox.snapshot)
            return
        }
        var persisted: MessageOutboxStore.Snapshot = [:]
        var heldInMemory = Set<PeerMessageKey>()
        for (peerID, queue) in outbox.snapshot {
            let chatPersists = predicate(peerID)
            var kept: [QueuedMessage] = []
            for message in queue {
                let key = PeerMessageKey(peerID: peerID, messageID: message.messageID)
                if chatPersists && !memoryOnlyMessages.contains(key) {
                    kept.append(message)
                } else {
                    heldInMemory.insert(key)
                }
            }
            if !kept.isEmpty {
                persisted[peerID] = kept
            }
        }
        // Rebuilt on every save, so it forgets messages that left the queue.
        memoryOnlyMessages = heldInMemory
        outboxStore.save(persisted)
    }

    /// A cold BLE restoration can launch before protected files are readable.
    /// The store initially returns an empty snapshot in that case, then calls
    /// back after first unlock. Merge by message ID instead of replacing work
    /// accepted during the locked wake, persist the union, and immediately
    /// resume normal delivery attempts.
    private func mergeRecoveredOutbox(_ recovered: MessageOutboxStore.Snapshot) {
        let evictions = outbox.merge(recovered)
        finishDrops(evictions)
        persistOutbox()
        flushAllOutbox()
        retryBridgeCourierDeposits()
    }

    /// Panic wipe: forget queued mail on disk and in memory.
    func wipeOutbox() {
        nostrRetryTask?.cancel()
        nostrRetryTask = nil
        for attempt in attempts.values {
            attempt.failover?.cancel()
            attempt.nostrCourierFallback?.cancel()
        }
        attempts.removeAll()
        for (peerID, queue) in outbox.snapshot {
            for message in queue {
                cancelPendingHandoff(message.messageID, for: peerID)
            }
        }
        outbox = PrivateMessageOutbox()
        memoryOnlyMessages.removeAll()
        favorites.removeAll()
        outboxStore?.wipe()
    }

    /// Returns true only when the receipt was handed to a transport that can
    /// deliver it (connected, or reachable with prompt delivery — never an
    /// offline Nostr transport whose send would be dropped).
    /// Prefers a transport that can deliver securely right now (established
    /// Noise session on BLE, or connected DM relay on Nostr), then a connected
    /// transport, then any promptly-deliverable reachable transport — avoiding
    /// throwing receipts into a stale BLE reachability retention window when
    /// Nostr is live, and avoiding burning receipts while offline.
    /// A false result means it was dropped (no route) and must NOT be recorded
    /// as sent, or the sender's message would stay unread forever — the receipt
    /// is retried on the next read scan (chat open / foreground / reconnect).
    /// Routes a `DELIVERED` ACK over the best available receipt transport
    /// (directly connected secure BLE first, then live Nostr, then multi-hop
    /// mesh). Returns `true` when handed to a live transport; `false` when no
    /// route can deliver the ACK right now.
    @discardableResult
    func sendDeliveryAck(for messageID: String, to peerID: PeerID) -> Bool {
        let transport = routes.receiptTransport(for: peerID)
        if let transport {
            SecureLogger.debug("Routing DELIVERED ack via \(type(of: transport)) to \(peerID.id.prefix(8))… id=\(messageID.prefix(8))…", category: .routing)
            transport.sendDeliveryAck(for: messageID, to: peerID)
            return true
        } else if !routes.transports.isEmpty {
            SecureLogger.debug("No reachable transport for DELIVERED ack to \(peerID.id.prefix(8))…", category: .routing)
        }
        return false
    }

    @discardableResult
    func sendReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) -> Bool {
        let transport = routes.receiptTransport(for: peerID)
        if let transport {
            SecureLogger.debug("Routing READ ack via \(type(of: transport)) to \(peerID.id.prefix(8))… id=\(receipt.originalMessageID.prefix(8))…", category: .routing)
            transport.sendReadReceipt(receipt, to: peerID)
            return true
        } else if !routes.transports.isEmpty {
            SecureLogger.debug("No reachable transport for READ ack to \(peerID.id.prefix(8))… — leaving unsent for retry", category: .routing)
        }
        return false
    }

    func cancelPendingFavoriteNotification(for peerID: PeerID) {
        favorites.cancel(for: peerID)
    }

    func clearPendingFavoriteNotifications() {
        favorites.removeAll()
    }

    func sendFavoriteNotification(
        to peerID: PeerID,
        isFavorite: Bool,
        recipientNpubHint: String? = nil,
        customFavoritePayload: String? = nil
    ) {
        favorites.send(
            to: peerID,
            isFavorite: isFavorite,
            recipientNpubHint: recipientNpubHint,
            customFavoritePayload: customFavoritePayload
        )
    }

    private func canTransmit(
        _ message: QueuedMessage,
        for peerID: PeerID,
        using transport: Transport,
        to sendPeerID: PeerID
    ) -> Bool {
        guard routes.canTransportCarry(transport, content: message.content) else { return false }
        guard let nostr = transport as? NostrTransport else { return true }
        guard routes.isTransportAllowed(nostr) else { return false }
        let key = PeerMessageKey(peerID: peerID, messageID: message.messageID)
        guard attempts[key]?.isPublishing != true else { return false }
        if let acceptedNpub = message.acceptedNostrRecipientNpub {
            guard let currentNpub = nostr.resolveRecipientNpub(for: sendPeerID) else { return false }
            return currentNpub != acceptedNpub
        }
        return true
    }

    private func transmit(_ message: QueuedMessage, for peerID: PeerID, using transport: Transport, to sendPeerID: PeerID) {
        guard let retained = outbox.message(message.messageID, for: peerID) else { return }
        let key = PeerMessageKey(peerID: peerID, messageID: message.messageID)
        // A direct connection can become a multi-hop route while a message
        // waits for a receipt. Recheck ownership on every mesh handoff so
        // only BLE retries a copy it queued for a new handshake.
        if !(transport is NostrTransport) {
            attempts[key, default: .init()].sentOverSecureSession = transport.canDeliverSecurely(to: sendPeerID)
        }
        if let pending = transport as? PendingPrivateMessageTransport {
            pending.sendPrivateMessage(
                message.content,
                to: sendPeerID,
                messageID: message.messageID,
                expiresAt: message.timestamp.addingTimeInterval(Self.messageTTLSeconds)
            )
            return
        }
        guard let nostr = transport as? NostrTransport else {
            transport.sendPrivateMessage(message.content, to: sendPeerID, recipientNickname: message.nickname, messageID: message.messageID)
            return
        }
        guard canTransmit(retained, for: peerID, using: nostr, to: sendPeerID) else { return }
        guard let token = attempts[key, default: .init()].beginRelayPublish() else { return }
        nostr.sendPrivateMessageConfirmed(message.content, to: sendPeerID, messageID: message.messageID, timestamp: retained.timestamp) { [weak self] accepted, receiptNpub in
            guard let self, self.attempts[key]?.finishRelayPublish(token, accepted: accepted) == true else { return }
            // The user may have blocked the peer while the relay answer was open.
            defer { self.dropMessagesToBlockedPeers() }
            guard accepted else {
                if nostr.hasConnectedDMRelay {
                    self.scheduleNostrRetryIfNeeded()
                }
                return
            }
            self.attempts[key]?.cancelNostrCourierFallback()
            if let receiptNpub {
                guard self.outbox.update(message.messageID, for: peerID, {
                    $0.acceptedNostrRecipientNpub = receiptNpub
                }) else { return }
                self.persistOutbox()
                // The route update may have already tried to flush while
                // this publication was in flight against the previous key.
                if let currentNpub = nostr.resolveRecipientNpub(for: sendPeerID), currentNpub != receiptNpub {
                    self.flushOutbox(for: sendPeerID)
                }
            } else {
                // Standard NIP-17 clients have no BitChat delivery ACK. The
                // relay OK is terminal for their outbox entry; the UI stays sent.
                self.markDelivered(message.messageID, from: [peerID])
            }
            self.onMessageSent?(message.messageID, peerID)
        }
    }

    /// A relay reconnect can also rescue a mesh send whose failover timer
    /// fired while the relays were offline. Leave any *current* mesh attempt
    /// its ACK window, and never spend a mesh retry on a relay-only event.
    func retryUnconfirmedNostrMessages(onRelayReconnect: Bool = false) {
        guard isNostrDeliveryAllowed?() ?? true,
              let nostr = nostrTransport,
              nostr.hasConnectedDMRelay else { return }
        if onRelayReconnect { favorites.flush() }
        let currentDate = now()
        var outboxChanged = false
        for (peerID, queue) in outbox.snapshot {
            guard nostr.isPeerReachable(peerID) && nostr.canDeliverPromptly(to: peerID) else { continue }
            for message in queue {
                let key = PeerMessageKey(peerID: peerID, messageID: message.messageID)
                guard attempts[key]?.failover == nil,
                      (onRelayReconnect || attempts[key]?.needsRelayRetry == true || message.sendAttempts == 0),
                      canTransmit(message, for: peerID, using: nostr, to: peerID) else { continue }
                guard outbox.message(message.messageID, for: peerID) != nil else { continue }
                if dropIfExpiredOrAtAttemptCap(message, for: peerID, now: currentDate, enforceAttemptCap: true) {
                    outboxChanged = true
                    continue
                }
                SecureLogger.debug(
                    "Retry unconfirmed Nostr PM for \(peerID.id.prefix(8))… id=\(message.messageID.prefix(8))…",
                    category: .routing
                )
                transmit(message, for: peerID, using: nostr, to: peerID)
                outboxChanged = outbox.recordAttempt(message.messageID, for: peerID) || outboxChanged
            }
        }
        if outboxChanged {
            persistOutbox()
        }
    }

    private func scheduleNostrRetryIfNeeded(delaySeconds: TimeInterval = 15) {
        guard nostrRetryTask == nil else { return }
        nostrRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.nostrRetryTask = nil
            self.retryUnconfirmedNostrMessages()
        }
    }

    /// Retries only messages that the router previously transmitted through
    /// an already-established secure session and that still await an ack.
    ///
    /// A peer restart can leave that local session looking usable until the
    /// replacement handshake arrives; the first ciphertext is then
    /// undecryptable remotely. BLE drains normal pre-handshake sends
    /// when authentication completes.
    func retrySecurePrivateMessagesAfterAuthentication(for peerIDAliases: [PeerID]) {
        var retriedMessageIDs = Set<String>()
        var outboxChanged = false
        let currentDate = now()

        let expandedAliases = outbox.expandedAliases(for: peerIDAliases)
        let candidates = outbox.entries(for: expandedAliases) { peerID, message in
            let key = PeerMessageKey(peerID: peerID, messageID: message.messageID)
            // Retry messages sent over a now-replaced secure session, plus
            // offline-queued messages (sendAttempts == 0) that BLE never
            // received before authentication. Connected pre-handshake sends
            // have sendAttempts == 1 and BLE drains those itself.
            return attempts[key]?.sentOverSecureSession == true || message.sendAttempts == 0
        }

        for candidate in candidates {
            let peerID = candidate.peerID
            let message = candidate.message
            let key = PeerMessageKey(peerID: peerID, messageID: message.messageID)
            guard retriedMessageIDs.insert(message.messageID).inserted,
                  attempts[key]?.sentOverSecureSession == true || message.sendAttempts == 0,
                  outbox.message(message.messageID, for: peerID) != nil,
                  let (transport, sendPeerID) = routes.connectedTarget(
                      for: peerID, fallbackAliases: peerIDAliases, content: message.content, requireSecure: true
                  ) else {
                continue
            }

            if dropIfExpiredOrAtAttemptCap(
                message,
                for: peerID,
                now: currentDate,
                enforceAttemptCap: true,
                attemptLogSuffix: "secure attempts"
            ) {
                outboxChanged = true
                continue
            }

            SecureLogger.debug(
                "Auth retry -> \(type(of: transport)) for \(peerID.id.prefix(8))… id=\(message.messageID.prefix(8))…",
                category: .routing
            )
            transmit(message, for: peerID, using: transport, to: sendPeerID)
            if transport.confirmsPrivateSendImmediately(to: sendPeerID) {
                let key = PeerMessageKey(peerID: peerID, messageID: message.messageID)
                attempts[key]?.cancelNostrCourierFallback()
                onMessageSent?(message.messageID, peerID)
            }
            if outbox.message(message.messageID, for: peerID) != nil {
                scheduleConnectedFailoverIfNeeded(messageID: message.messageID, for: peerID, excluding: transport)
            }
            outboxChanged = outbox.recordAttempt(message.messageID, for: peerID) || outboxChanged
        }

        if outboxChanged {
            persistOutbox()
        }
    }

    /// A relayed announce can restore a route without a direct connection
    /// event. Only hand off offline mail here. Repeated announces must not
    /// spend the retry budget of messages already waiting for a receipt.
    func flushUnsentMeshMessages(for peers: [PeerID], via mesh: Transport) {
        guard !outbox.snapshot.isEmpty, !peers.isEmpty else { return }
        let announced = Set(peers.map { $0.toShort() })
        let aliases = outbox.snapshot.keys.filter { peerID in
            let shortID = peerID.toShort()
            return announced.contains(shortID)
                && !mesh.isPeerConnected(shortID)
                && mesh.isPeerReachable(shortID)
                && mesh.canDeliverPromptly(to: shortID)
        }.sorted()
        let entries = outbox.entries(for: aliases) { _, message in
            message.sendAttempts == 0 && routes.canTransportCarry(mesh, content: message.content)
        }
        let currentDate = now()
        var changed = false
        for entry in entries {
            if flushQueuedMessage(entry.message, for: entry.peerID, fallbackPeerID: entry.peerID.toShort(), now: currentDate) {
                changed = true
            }
        }
        if changed { persistOutbox() }
    }

    func flushOutbox(for peerID: PeerID) {
        favorites.flush(for: peerID)
        let aliases = outbox.aliases(for: peerID)
        if flushOutboxAliases(aliases, fallbackPeerID: peerID, now: now()) {
            persistOutbox()
        }
    }

    private func flushOutboxAliases(
        _ aliases: [PeerID],
        fallbackPeerID: PeerID?,
        now currentDate: Date
    ) -> Bool {
        guard !aliases.isEmpty else { return false }
        if aliases.count == 1, let single = aliases.first {
            guard let queued = outbox.snapshot[single], !queued.isEmpty else { return false }
            SecureLogger.debug("Flushing outbox for \(single.id.prefix(8))… count=\(queued.count)", category: .routing)

            var outboxChanged = false
            for message in queued {
                if flushQueuedMessage(message, for: single, fallbackPeerID: fallbackPeerID, now: currentDate) {
                    outboxChanged = true
                }
            }
            return outboxChanged
        }

        let entries = outbox.entries(for: aliases)
        guard !entries.isEmpty else { return false }
        SecureLogger.debug("Flushing outbox across \(aliases.count) aliases count=\(entries.count)", category: .routing)

        var outboxChanged = false
        for entry in entries {
            let effectiveFallback = fallbackPeerID ?? aliases.first(where: { $0 != entry.peerID })
            if flushQueuedMessage(entry.message, for: entry.peerID, fallbackPeerID: effectiveFallback, now: currentDate) {
                outboxChanged = true
            }
        }
        return outboxChanged
    }

    private func flushQueuedMessage(
        _ message: QueuedMessage,
        for peerID: PeerID,
        fallbackPeerID: PeerID?,
        now: Date
    ) -> Bool {
        // A synchronous ack from an earlier send in this flush may have
        // removed an entry from the live outbox. The snapshot is only an
        // iteration order; never use it to recreate removed messages.
        guard outbox.message(message.messageID, for: peerID) != nil else { return false }

        // Only a DM with an open relay answer can still be here after a block.
        guard isRecipientBlocked?(peerID) != true else { return false }

        // Skip expired messages (TTL exceeded)
        if dropIfExpiredOrAtAttemptCap(message, for: peerID, now: now, enforceAttemptCap: false) {
            return true
        }

        let aliases = fallbackPeerID.map { [$0] } ?? []
        if let (transport, sendPeerID) = routes.connectedTarget(
            for: peerID, fallbackAliases: aliases, content: message.content, requireSecure: true
        ) {
            // Bound actual secure transmissions for peers that never ack.
            if dropIfExpiredOrAtAttemptCap(message, for: peerID, now: now, enforceAttemptCap: true) {
                return true
            }
            SecureLogger.debug("Outbox -> \(type(of: transport)) (connected) for \(peerID.id.prefix(8))… id=\(message.messageID.prefix(8))…", category: .routing)
            transmit(message, for: peerID, using: transport, to: sendPeerID)
            if transport.confirmsPrivateSendImmediately(to: sendPeerID) {
                let key = PeerMessageKey(peerID: peerID, messageID: message.messageID)
                attempts[key]?.cancelNostrCourierFallback()
                onMessageSent?(message.messageID, peerID)
            }
            scheduleConnectedFailoverIfNeeded(messageID: message.messageID, for: peerID, excluding: transport)
            return outbox.recordAttempt(message.messageID, for: peerID)
        }

        if let (transport, sendPeerID) = routes.connectedTarget(
            for: peerID, fallbackAliases: aliases, content: message.content, requireSecure: false
        ) {
            // Connected without a secure session: send over the live link
            // without burning the attempt cap (bounded by 24h TTL + FIFO cap).
            // Mark an unsent (0-attempt) entry as handed off to BLE so the
            // subsequent authentication callback does not duplicate it.
            SecureLogger.debug("Outbox -> \(type(of: transport)) (connected, no secure session) for \(peerID.id.prefix(8))… id=\(message.messageID.prefix(8))…", category: .routing)
            transmit(message, for: peerID, using: transport, to: sendPeerID)
            scheduleConnectedFailoverIfNeeded(messageID: message.messageID, for: peerID, excluding: transport)
            return outbox.markHandoff(message.messageID, for: peerID)
        }

        let targets = routes.promptReachableTargets(for: peerID, fallbackPeerID: fallbackPeerID)
        guard let (transport, sendPeerID) = targets.first(where: { canTransmit(message, for: peerID, using: $0.0, to: $0.1) }) else {
            return false
        }

        // Reachability without a connection: mesh first, as in `sendPrivate`.
        // Send only on the first promptly deliverable transport (never burn
        // attempts against an offline Nostr queue), bounded by attempt count
        // for silent peers; the unacked failover reaches Nostr in time.
        if dropIfExpiredOrAtAttemptCap(message, for: peerID, now: now, enforceAttemptCap: true) {
            return true
        }
        SecureLogger.debug("Outbox -> \(type(of: transport)) (reachable/prompt) for \(peerID.id.prefix(8))… id=\(message.messageID.prefix(8))…", category: .routing)
        transmit(message, for: peerID, using: transport, to: sendPeerID)
        // Nostr-only sends advance `.sending` → `.sent` when NIP-01 `OK` arrives
        // from the relay.
        if transport.confirmsPrivateSendImmediately(to: sendPeerID) {
            let key = PeerMessageKey(peerID: peerID, messageID: message.messageID)
            attempts[key]?.cancelNostrCourierFallback()
            onMessageSent?(message.messageID, peerID)
        }
        scheduleConnectedFailoverIfNeeded(messageID: message.messageID, for: peerID, excluding: transport)
        return outbox.recordAttempt(message.messageID, for: peerID)
    }

    /// Immediately fails over unacked retained messages for a peer whose
    /// transport just disconnected (e.g. BLE peer walked out of range) to any
    /// alternate transport that can deliver promptly (e.g. live Nostr relays).
    func failOverOutbox(for peerIDAliases: [PeerID], excluding disconnectedTransport: Transport) {
        let expandedAliases = outbox.expandedAliases(for: peerIDAliases)
        guard !expandedAliases.isEmpty else { return }

        let entries = outbox.entries(for: expandedAliases)
        guard !entries.isEmpty else { return }

        let currentDate = now()
        var sentMessageIDs = Set<String>()
        var outboxChanged = false
        for entry in entries {
            let peerID = entry.peerID
            let message = entry.message
            guard sentMessageIDs.insert(message.messageID).inserted,
                  outbox.message(message.messageID, for: peerID) != nil else {
                continue
            }
            if failOver(message, for: peerID, aliases: peerIDAliases, excluding: disconnectedTransport, now: currentDate) {
                outboxChanged = true
            }
        }

        if outboxChanged {
            persistOutbox()
        }
    }

    /// Schedules a bounded failover check after sending a PM over a connected
    /// or mesh-reachable non-Nostr transport (e.g. BLE). If no delivery/read ACK clears the
    /// retained entry before `connectedTransportFailoverDelaySeconds`, the same
    /// message ID fails over to any live alternate prompt transport (such as
    /// Nostr relays) instead of stalling on a half-dead BLE link.
    private func scheduleConnectedFailoverIfNeeded(
        messageID: String,
        for peerID: PeerID,
        excluding transport: Transport
    ) {
        // A newer send replaces an older timer, even a Nostr send that arms
        // none; otherwise a stale mesh timer sends the same DM to Nostr again.
        let key = PeerMessageKey(peerID: peerID, messageID: messageID)
        attempts[key]?.cancelFailover()
        guard outbox.message(messageID, for: peerID) != nil,
              !(transport is NostrTransport),
              routes.transports.contains(where: { $0 !== transport }) else {
            return
        }
        let delayNs = UInt64(connectedTransportFailoverDelaySeconds * 1_000_000_000)
        attempts[key, default: .init()].failover = Task { @MainActor [weak self, weak transport] in
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            guard !Task.isCancelled, let self, let transport else { return }
            self.attempts[key]?.failover = nil
            self.failOverUnackedMessage(messageID: messageID, for: peerID, excluding: transport)
        }
    }

    /// Fails over a single still-unacked retained message from a silent
    /// connected transport to any live alternate prompt transport. Receivers
    /// deduplicate by `messageID`, so this is safe even if the original link
    /// delivers late.
    func failOverUnackedMessage(
        messageID: String,
        for peerID: PeerID,
        excluding staleTransport: Transport
    ) {
        guard let message = outbox.message(messageID, for: peerID) else { return }
        if failOver(message, for: peerID, aliases: outbox.aliases(for: peerID), excluding: staleTransport, now: now()) {
            persistOutbox()
        }
    }

    /// Timer expiry and a reported disconnect use the same receipt and
    /// retry rules. The caller commits once after processing its batch.
    private func failOver(
        _ message: QueuedMessage, for peerID: PeerID, aliases: [PeerID],
        excluding staleTransport: Transport, now: Date
    ) -> Bool {
        let messageID = message.messageID
        let targets = routes.alternatePromptTargets(
            for: peerID,
            fallbackAliases: aliases,
            excluding: staleTransport
        ).filter { canTransmit(message, for: peerID, using: $0.0, to: $0.1) }
        guard !targets.isEmpty else { return false }
        if dropIfExpiredOrAtAttemptCap(message, for: peerID, now: now, enforceAttemptCap: true) {
            return true
        }
        let key = PeerMessageKey(peerID: peerID, messageID: messageID)
        attempts[key]?.sentOverSecureSession = false
        attempts[key]?.cancelFailover()
        let confirmed = targets.contains { $0.0.confirmsPrivateSendImmediately(to: $0.1) }
        for (transport, sendPeerID) in targets {
            SecureLogger.info(
                "Unacked failover from \(type(of: staleTransport)) to \(type(of: transport)) for \(peerID.id.prefix(8))… id=\(messageID.prefix(8))…",
                category: .routing
            )
            transmit(message, for: peerID, using: transport, to: sendPeerID)
        }
        if confirmed {
            onMessageSent?(messageID, peerID)
        }
        return outbox.recordAttempt(messageID, for: peerID)
    }

    /// Removes and drops `message` when its TTL has expired or (when
    /// `enforceAttemptCap` is true) it has reached `maxSendAttempts`.
    private func dropIfExpiredOrAtAttemptCap(
        _ message: QueuedMessage,
        for peerID: PeerID,
        now: Date,
        enforceAttemptCap: Bool,
        attemptLogSuffix: String = "attempts"
    ) -> Bool {
        if now.timeIntervalSince(message.timestamp) > Self.messageTTLSeconds {
            SecureLogger.debug("⏰ Expired queued message for \(peerID.id.prefix(8))… id=\(message.messageID.prefix(8))… (age: \(Int(now.timeIntervalSince(message.timestamp)))s)", category: .routing)
            if outbox.remove(message.messageID, for: peerID) {
                finishDrops([(peerID, message)])
                return true
            }
            return false
        }
        guard enforceAttemptCap, message.sendAttempts >= Self.maxSendAttempts else {
            return false
        }
        SecureLogger.warning(
            "📤 Dropping unacked PM for \(peerID.id.prefix(8))… id=\(message.messageID.prefix(8))… after \(message.sendAttempts) \(attemptLogSuffix)",
            category: .routing
        )
        if outbox.remove(message.messageID, for: peerID) {
            finishDrops([(peerID, message)])
            return true
        }
        return false
    }

    func flushAllOutbox() {
        // DMs loaded from disk can be older than the block.
        dropMessagesToBlockedPeers()
        favorites.flush()
        var anyChanged = false
        var visited = Set<PeerID>()
        let currentDate = now()
        for key in outbox.snapshot.keys.sorted() {
            guard visited.insert(key).inserted else { continue }
            let aliases = outbox.aliases(for: key)
            visited.formUnion(aliases)
            if flushOutboxAliases(aliases, fallbackPeerID: nil, now: currentDate) {
                anyChanged = true
            }
        }
        if anyChanged {
            persistOutbox()
        }
    }

    /// Periodically clean up expired messages from all outboxes
    func cleanupExpiredMessages() {
        let expired = outbox.removeExpired(at: now())
        finishDrops(expired)
        if !expired.isEmpty { persistOutbox() }
    }
}
