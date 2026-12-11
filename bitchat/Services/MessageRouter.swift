import BitLogger
import BitFoundation
import Foundation

/// Trust and identity lookups the router needs to pick couriers. Backed by
/// the favorites store in production; injectable for tests.
struct CourierDirectory {
    /// Noise static key for a peer we can address while they're offline.
    var noiseKey: (PeerID) -> Data?
    /// Whether a peer (by Noise static key) is a mutual favorite — the
    /// preferred courier tier. Verified non-favorites are the fallback tier,
    /// read off the transport snapshot.
    var isTrustedCourier: (Data) -> Bool

    @MainActor
    static func favoritesBacked() -> CourierDirectory {
        CourierDirectory(
            noiseKey: { peerID in
                // Offline favorites are addressed by the full 64-hex
                // noise-key ID, which carries the key itself; the favorites
                // lookup only resolves short 16-hex IDs.
                peerID.noiseKey
                    ?? FavoritesPersistenceService.shared.getFavoriteStatus(forPeerID: peerID)?.peerNoisePublicKey
            },
            isTrustedCourier: { noiseKey in
                FavoritesPersistenceService.shared.isMutualFavorite(noiseKey)
            }
        )
    }
}

/// Routes messages using available transports (Mesh, Nostr, etc.)
@MainActor
final class MessageRouter {
    typealias QueuedMessage = MessageOutboxStore.QueuedMessage

    private struct PeerMessageKey: Hashable {
        // periphery:ignore - read only via the synthesized Hashable
        // conformance (dictionary-key identity), which the indexer
        // cannot attribute; see retain_codable_properties in .periphery.yml
        // for the same class of false positive.
        let peerID: PeerID
        let messageID: String
    }

    private let transports: [Transport]
    var nostrTransport: NostrTransport? {
        transports.first(where: { $0 is NostrTransport }) as? NostrTransport
    }
    private let now: () -> Date
    private let courierDirectory: CourierDirectory
    private let outboxStore: MessageOutboxStore?
    private let connectedTransportFailoverDelaySeconds: TimeInterval
    /// Extra wait before the unacked failover of a pre-handshake send, used
    /// only if the handshake still runs at the deadline. It covers the longer
    /// Noise timeout, after which one lost handshake message is retried.
    private let handshakeFailoverGraceSeconds: TimeInterval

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

    private func hasPromptDeliveryRoute(for peerID: PeerID) -> Bool {
        transports.contains {
            isTransportAllowed($0) && $0.isPeerReachable(peerID) && $0.canDeliverPromptly(to: peerID)
        }
    }

    private func isAcceptedByCurrentNostrRoute(_ message: QueuedMessage, for peerID: PeerID) -> Bool {
        guard let acceptedNpub = message.acceptedNostrRecipientNpub else { return false }
        if let currentNpub = nostrTransport?.resolveRecipientNpub(for: peerID) {
            return currentNpub == acceptedNpub
        }
        return true
    }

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
        let hasCourierTransports = transports.contains { $0 is MeshCourierTransporting }
        guard bridgeCourierDeposit != nil || hasCourierTransports else { return }
        let currentDate = now()
        for (peerID, queue) in outbox {
            guard courierDirectory.noiseKey(peerID) != nil else { continue }
            guard !hasPromptDeliveryRoute(for: peerID) else { continue }
            for message in queue
            where currentDate.timeIntervalSince(message.timestamp) <= Self.messageTTLSeconds
                && PrivateMessagePacket.contentFitsOnWire(message.content)
                && !isAcceptedByCurrentNostrRoute(message, for: peerID) {
                attemptCourierDeposit(messageID: message.messageID, for: peerID)
            }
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
    /// Per-message failover timers for PMs sent over a connected or
    /// mesh-reachable non-Nostr transport (e.g. BLE). If the peer silently went
    /// off BLE while the OS kept the ACL link alive (macOS↔iOS Control Center
    /// Bluetooth toggle), or left the BLE retention window, no `DELIVERED` ACK
    /// arrives; once this timer fires, the router fails the same `messageID`
    /// over to any live alternate prompt transport (Nostr).
    private var connectedFailoverTasks: [PeerMessageKey: Task<Void, Never>] = [:]
    private var bridgeDepositsInFlight = Set<PeerMessageKey>()
    /// Retained outbox messages whose latest Nostr send did not receive a
    /// NIP-01 `OK` from any relay (e.g. half-dead socket or transient relay
    /// rejection while `isDMRelayConnected` remained true). Only these entries
    /// (and unsent `sendAttempts == 0` entries) are retried on the Nostr retry
    /// timer so already-accepted messages never spam relays.
    private var unconfirmedNostrMessages = Set<PeerMessageKey>()
    /// The token belongs to one retained entry. A late result after an ACK,
    /// eviction or wipe must never update a later send reusing the same ID.
    private var inFlightNostrPublishes: [PeerMessageKey: UUID] = [:]
    /// Returns `true` when the target peer or Nostr recipient is blocked and
    /// must not receive favorite control signals (to prevent liveness leaks).
    var isFavoriteRecipientBlocked: ((_ peerID: PeerID, _ nostrNpub: String?) -> Bool)?
    /// Returns `true` when Nostr DM delivery and retries are currently allowed
    /// by app/privacy activation and panic-recovery state.
    var isNostrDeliveryAllowed: (@MainActor () -> Bool)?

    private struct PendingFavoriteNotification {
        let isFavorite: Bool
        let cachedNostrNpub: String?
        let senderNostrPubkeyHex: String?
    }

    /// Latest desired `[FAVORITED]` / `[UNFAVORITED]` notification for a peer
    /// that had no live BLE or Nostr route when toggled; flushed automatically
    /// on BLE reconnect or DM relay reconnect. Captures any known Nostr npub
    /// so unfavoriting a one-sided favorite (which immediately deletes the
    /// persisted record) still delivers `[UNFAVORITED]` once relays reconnect.
    private var pendingFavoriteNotifications: [PeerID: PendingFavoriteNotification] = [:]
    private nonisolated(unsafe) var favoritesObserver: NSObjectProtocol?

    private var outbox: [PeerID: [QueuedMessage]] = [:]
    /// Peer/message pairs whose latest router-owned transmission used an
    /// already-established secure session and still await an ack. Peer scope
    /// is required because message IDs are not globally unique across direct
    /// conversations. This deliberately excludes messages handed to BLE while
    /// a handshake is pending: BLE owns those sends and drains its queue after
    /// authentication, so retrying them here would duplicate every normal
    /// first-handshake DM.
    private var secureTransmissions = Set<PeerMessageKey>()

    // Outbox limits to prevent unbounded memory growth
    private static let maxMessagesPerPeer = 100
    private static let messageTTLSeconds: TimeInterval = 24 * 60 * 60 // 24 hours
    // Bound actual sends that never receive an ack, whether they used weak
    // reachability or an apparently secure session that keeps being replaced.
    // Connected pre-handshake sends are transport-owned and do not burn this
    // cap because BLE queues/drains them itself.
    private static let maxSendAttempts = 8
    // Redundant couriers improve delivery odds; receivers dedup by message ID.
    private static let maxCouriersPerMessage = 3
    static let defaultConnectedTransportFailoverDelaySeconds: TimeInterval = 4.0
    /// A lost handshake message is retried after a Noise timeout: 10 s for an
    /// initiator, 20 s for a responder that retries after a lost message 3.
    static let defaultHandshakeFailoverGraceSeconds: TimeInterval = max(
        NoiseSecurityConstants.ordinaryHandshakeTimeout,
        NoiseSecurityConstants.ordinaryResponderHandshakeTimeout
    )

    init(
        transports: [Transport],
        now: @escaping () -> Date = Date.init,
        courierDirectory: CourierDirectory? = nil,
        outboxStore: MessageOutboxStore? = nil,
        connectedTransportFailoverDelaySeconds: TimeInterval = MessageRouter.defaultConnectedTransportFailoverDelaySeconds,
        handshakeFailoverGraceSeconds: TimeInterval = MessageRouter.defaultHandshakeFailoverGraceSeconds
    ) {
        self.transports = transports
        self.now = now
        self.courierDirectory = courierDirectory ?? .favoritesBacked()
        self.outboxStore = outboxStore
        self.connectedTransportFailoverDelaySeconds = max(0, connectedTransportFailoverDelaySeconds)
        self.handshakeFailoverGraceSeconds = max(0, handshakeFailoverGraceSeconds)
        self.outbox = outboxStore?.load() ?? [:]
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
            if let data = note.userInfo?["peerPublicKey"] as? Data {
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
        for task in connectedFailoverTasks.values {
            task.cancel()
        }
        if let favoritesObserver {
            NotificationCenter.default.removeObserver(favoritesObserver)
        }
    }

    // MARK: - Transport Selection

    private func isTransportAllowed(_ transport: Transport) -> Bool {
        guard transport is NostrTransport else { return true }
        return isNostrDeliveryAllowed?() ?? true
    }

    /// BLE mesh transports stay strictly on the legacy 255-byte `0x01` limit
    /// until capability-gated, while Nostr may also carry extended `0x02`
    /// `[bitchat-media:v1:...]` remote media markers.
    private func canTransportCarry(_ transport: Transport, content: String) -> Bool {
        if PrivateMessagePacket.contentFitsOnWire(content) {
            return true
        }
        return transport is NostrTransport
            && PrivateMessagePacket.contentFitsOnNostrWire(content)
    }

    private func reachableTransport(for peerID: PeerID, content: String? = nil) -> Transport? {
        transports.first { transport in
            isTransportAllowed(transport)
                && (content.map { canTransportCarry(transport, content: $0) } ?? true)
                && transport.isPeerReachable(peerID)
        }
    }

    private func connectedTransport(for peerID: PeerID, content: String? = nil) -> Transport? {
        transports.first { transport in
            isTransportAllowed(transport)
                && (content.map { canTransportCarry(transport, content: $0) } ?? true)
                && transport.isPeerConnected(peerID)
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

        if let transport = connectedTransport(for: peerID, content: content), transport.canDeliverSecurely(to: peerID) {
            // Even an established Noise session can be stale after the peer
            // restarts or replaces its app. Persist before handing the packet
            // to the transport so a fast ack cannot race ahead of retention,
            // then keep the copy until a delivery/read ack clears it. A
            // replacement handshake will retry this same message ID, which
            // receivers deduplicate.
            enqueue(message, for: peerID)
            secureTransmissions.insert(PeerMessageKey(peerID: peerID, messageID: messageID))
            SecureLogger.info("Routing PM via \(type(of: transport)) (connected) to \(peerID.id.prefix(8))… id=\(messageID.prefix(8))…", category: .routing)
            transmit(message, for: peerID, using: transport, to: peerID)
            scheduleConnectedFailoverIfNeeded(messageID: messageID, for: peerID, excluding: transport)
            return
        }

        if let transport = connectedTransport(for: peerID, content: content) {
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
            secureTransmissions.remove(PeerMessageKey(peerID: peerID, messageID: messageID))
            transmit(message, for: peerID, using: transport, to: peerID)
            attemptCourierDeposit(messageID: messageID, for: peerID)
            scheduleConnectedFailoverIfNeeded(messageID: messageID, for: peerID, excluding: transport, handshakePeerID: peerID)
            return
        }

        if let transport = transports.first(where: {
            isTransportAllowed($0)
                && canTransportCarry($0, content: content)
                && $0.isPeerReachable(peerID)
                && $0.canDeliverPromptly(to: peerID)
        }) {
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

        if let transport = reachableTransport(for: peerID, content: content) {
            // Reachable without prompt delivery means the send only joins a
            // transport queue (or drops while offline, e.g. Nostr with relays
            // down). Keep `sendAttempts = 0` so offline sends never burn the
            // retry budget before relays reconnect, hand off to the transport
            // (so Tor-warmup queues still work), and deposit a sealed copy
            // with couriers in parallel.
            var unsent = message
            unsent.sendAttempts = 0
            enqueue(unsent, for: peerID)
            SecureLogger.info("Routing PM via \(type(of: transport)) (reachable, not prompt) to \(peerID.id.prefix(8))… id=\(messageID.prefix(8))…", category: .routing)
            transmit(message, for: peerID, using: transport, to: peerID)
            attemptCourierDeposit(messageID: messageID, for: peerID)
        } else {
            var unsent = message
            unsent.sendAttempts = 0
            enqueue(unsent, for: peerID)
            SecureLogger.info("Queued PM for \(peerID.id.prefix(8))… (no reachable transport) id=\(messageID.prefix(8))… queue=\(outbox[peerID]?.count ?? 0)", category: .routing)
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
    private func attemptCourierDeposit(messageID: String, for peerID: PeerID) {
        guard let recipientKey = courierDirectory.noiseKey(peerID),
              let entry = queuedMessage(messageID, for: peerID),
              PrivateMessagePacket.contentFitsOnWire(entry.content) else { return }
        // The bridge drop needs no connected courier — only the recipient
        // key — so it runs before the courier-slot bookkeeping.
        requestBridgeCourierDeposit(entry, for: peerID, recipientKey: recipientKey)
        let remainingSlots = Self.maxCouriersPerMessage - entry.depositedCourierKeys.count
        guard remainingSlots > 0 else { return }

        for transport in transports {
            guard let courierTransport = transport as? MeshCourierTransporting else { continue }
            let couriers = eligibleCouriers(
                on: transport,
                recipientKey: recipientKey,
                excluding: entry.depositedCourierKeys,
                limit: remainingSlots
            )
            guard !couriers.isEmpty else { continue }
            if courierTransport.sendCourierMessage(entry.content, messageID: messageID, recipientNoiseKey: recipientKey, via: couriers.map(\.peerID)) {
                SecureLogger.info("📦 PM \(messageID.prefix(8))… handed to \(couriers.count) courier(s) for \(peerID.id.prefix(8))…", category: .routing)
                recordCourierDeposit(messageID: messageID, for: peerID, courierKeys: couriers.map(\.noiseKey))
                onMessageCarried?(messageID, peerID)
                return
            }
        }
    }

    /// A courier candidate just connected: hand them any queued mail they are
    /// not already carrying. This is what turns couriering from "a favorite
    /// happened to be around at send time" into eventual spread — deposits
    /// retry as eligible peers appear, until each message rides with
    /// `maxCouriersPerMessage` distinct couriers or expires.
    func courierBecameAvailable(_ peerID: PeerID) {
        for transport in transports {
            guard let courierTransport = transport as? MeshCourierTransporting else { continue }
            guard transport.isPeerConnected(peerID),
                  let snapshot = transport.currentPeerSnapshots().first(where: { $0.peerID == peerID && $0.isConnected }),
                  let courierKey = snapshot.noisePublicKey,
                  courierDirectory.isTrustedCourier(courierKey) || snapshot.isVerified else { continue }

            let currentDate = now()
            var depositedAny = false
            for (recipient, queue) in outbox {
                // Mail *to* this peer flushes directly on connect, and mail
                // whose recipient already has a prompt route (e.g. live Nostr
                // relays or reachable mesh) does not need physical couriers.
                guard recipient != peerID,
                      !hasPromptDeliveryRoute(for: recipient),
                      let recipientKey = courierDirectory.noiseKey(recipient),
                      recipientKey != courierKey else { continue }
                for message in queue {
                    guard PrivateMessagePacket.contentFitsOnWire(message.content),
                          !isAcceptedByCurrentNostrRoute(message, for: recipient),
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

    private struct CourierCandidate {
        let peerID: PeerID
        let noiseKey: Data
    }

    private func eligibleCouriers(
        on transport: Transport,
        recipientKey: Data,
        excluding excludedKeys: Set<Data>,
        limit: Int
    ) -> [CourierCandidate] {
        guard limit > 0 else { return [] }
        let candidates = transport.currentPeerSnapshots().compactMap { snapshot -> (CourierCandidate, isFavorite: Bool)? in
            guard snapshot.isConnected,
                  let key = snapshot.noisePublicKey,
                  key != recipientKey,
                  !excludedKeys.contains(key) else { return nil }
            let isFavorite = courierDirectory.isTrustedCourier(key)
            guard isFavorite || snapshot.isVerified else { return nil }
            return (CourierCandidate(peerID: snapshot.peerID, noiseKey: key), isFavorite)
        }
        return candidates
            .sorted { $0.isFavorite && !$1.isFavorite }
            .prefix(limit)
            .map(\.0)
    }

    private func queuedMessage(_ messageID: String, for peerID: PeerID) -> QueuedMessage? {
        outbox[peerID]?.first { $0.messageID == messageID }
    }

    private func requestBridgeCourierDeposit(
        _ message: QueuedMessage,
        for peerID: PeerID,
        recipientKey: Data
    ) {
        let inFlightKey = PeerMessageKey(peerID: peerID, messageID: message.messageID)
        guard let bridgeCourierDeposit,
              bridgeDepositsInFlight.insert(inFlightKey).inserted else { return }
        bridgeCourierDeposit(message.content, message.messageID, recipientKey) { [weak self] succeeded in
            guard let self else { return }
            self.bridgeDepositsInFlight.remove(inFlightKey)
            // A direct delivery may have cleared the outbox while the relay
            // confirmation was in flight; do not regress its UI state.
            // A relay-accepted drop traveled over the internet, not with a
            // physical friend, so promote `.sending`/`.carried` → `.sent`.
            guard succeeded, self.queuedMessage(message.messageID, for: peerID) != nil else { return }
            self.onMessageSent?(message.messageID, peerID)
        }
    }

    private func recordCourierDeposit(messageID: String, for peerID: PeerID, courierKeys: [Data], persist: Bool = true) {
        guard var queue = outbox[peerID],
              let index = queue.firstIndex(where: { $0.messageID == messageID }) else { return }
        queue[index].depositedCourierKeys.formUnion(courierKeys)
        outbox[peerID] = queue
        if persist {
            persistOutbox()
        }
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

    private func clearRetainedMessage(_ messageID: String, for peerIDs: Set<PeerID>?) -> Bool {
        let targetPeers = peerIDs.map(Array.init) ?? Array(outbox.keys)
        var cleared = false
        for peerID in targetPeers {
            guard let queue = outbox[peerID] else { continue }
            let filtered = queue.filter { $0.messageID != messageID }
            guard filtered.count != queue.count else { continue }
            outbox[peerID] = filtered.isEmpty ? nil : filtered
            cleared = true
        }
        if let peerIDs {
            for peerID in peerIDs {
                let key = PeerMessageKey(peerID: peerID, messageID: messageID)
                secureTransmissions.remove(key)
                unconfirmedNostrMessages.remove(key)
                inFlightNostrPublishes.removeValue(forKey: key)
                connectedFailoverTasks.removeValue(forKey: key)?.cancel()
            }
        } else {
            secureTransmissions = secureTransmissions.filter { $0.messageID != messageID }
            unconfirmedNostrMessages = unconfirmedNostrMessages.filter { $0.messageID != messageID }
            inFlightNostrPublishes = inFlightNostrPublishes.filter { $0.key.messageID != messageID }
            let matchingKeys = connectedFailoverTasks.keys.filter { $0.messageID == messageID }
            for key in matchingKeys {
                connectedFailoverTasks.removeValue(forKey: key)?.cancel()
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
        var message = message
        var queue = outbox[peerID] ?? []
        // Re-sending an already-queued ID replaces the entry (keeps attempt
        // count fresh) but must not forget which couriers already carry it,
        // or the replacement re-burns the same courier slots.
        if let existing = queue.firstIndex(where: { $0.messageID == message.messageID }) {
            message.acceptedNostrRecipientNpub = queue[existing].acceptedNostrRecipientNpub
            message.depositedCourierKeys.formUnion(queue[existing].depositedCourierKeys)
            queue.remove(at: existing)
        }
        queue.append(message)

        // Enforce per-peer size limit with FIFO eviction
        if queue.count > Self.maxMessagesPerPeer {
            let evicted = queue.removeFirst()
            SecureLogger.warning("📤 Outbox overflow for \(peerID.id.prefix(8))… - evicted oldest message: \(evicted.messageID.prefix(8))…", category: .routing)
            dropMessage(evicted, for: peerID)
        }
        outbox[peerID] = queue
        persistOutbox()
    }

    @discardableResult
    private func removeQueuedMessage(_ messageID: String, for peerID: PeerID) -> Bool {
        guard let queue = outbox[peerID],
              let index = queue.firstIndex(where: { $0.messageID == messageID }) else {
            return false
        }
        var updated = queue
        updated.remove(at: index)
        outbox[peerID] = updated.isEmpty ? nil : updated
        return true
    }

    @discardableResult
    private func incrementSendAttemptsIfQueued(_ messageID: String, for peerID: PeerID) -> Bool {
        guard var queue = outbox[peerID],
              let index = queue.firstIndex(where: { $0.messageID == messageID }) else {
            // A synchronous delivery/read ack may have cleared the retained
            // copy while `sendPrivateMessage` was on the stack. Never
            // resurrect it from the flush snapshot.
            return false
        }
        queue[index].sendAttempts += 1
        outbox[peerID] = queue
        return true
    }

    /// Marks an offline-queued (`sendAttempts == 0`) message as handed off to
    /// a connected pre-handshake link without burning past 1 on subsequent
    /// insecure flushes. Prevents `retrySecurePrivateMessagesAfterAuthentication`
    /// from duplicating the message BLE's handshake queue already drains.
    @discardableResult
    private func markPreHandshakeHandoffIfUnsent(_ messageID: String, for peerID: PeerID) -> Bool {
        guard var queue = outbox[peerID],
              let index = queue.firstIndex(where: { $0.messageID == messageID }),
              queue[index].sendAttempts == 0 else {
            return false
        }
        queue[index].sendAttempts = 1
        outbox[peerID] = queue
        return true
    }

    private func dropMessage(_ message: QueuedMessage, for peerID: PeerID) {
        let key = PeerMessageKey(peerID: peerID, messageID: message.messageID)
        secureTransmissions.remove(key)
        unconfirmedNostrMessages.remove(key)
        inFlightNostrPublishes.removeValue(forKey: key)
        connectedFailoverTasks.removeValue(forKey: key)?.cancel()
        // A relay has already accepted this message. Expiring its optional
        // mesh retry cannot establish that delivery failed.
        if message.acceptedNostrRecipientNpub == nil {
            onMessageDropped?(message.messageID, peerID)
        }
    }

    private func persistOutbox() {
        outboxStore?.save(outbox)
    }

    /// A cold BLE restoration can launch before protected files are readable.
    /// The store initially returns an empty snapshot in that case, then calls
    /// back after first unlock. Merge by message ID instead of replacing work
    /// accepted during the locked wake, persist the union, and immediately
    /// resume normal delivery attempts.
    private func mergeRecoveredOutbox(_ recovered: MessageOutboxStore.Snapshot) {
        var merged = MessageOutboxStore.merge(outbox, recovered)
        for (peerID, var queue) in merged where queue.count > Self.maxMessagesPerPeer {
            let overflow = queue.count - Self.maxMessagesPerPeer
            for dropped in queue.prefix(overflow) {
                dropMessage(dropped, for: peerID)
            }
            queue.removeFirst(overflow)
            merged[peerID] = queue
        }
        outbox = merged
        persistOutbox()
        flushAllOutbox()
        retryBridgeCourierDeposits()
    }

    /// Panic wipe: forget queued mail on disk and in memory.
    func wipeOutbox() {
        nostrRetryTask?.cancel()
        nostrRetryTask = nil
        for task in connectedFailoverTasks.values {
            task.cancel()
        }
        connectedFailoverTasks.removeAll()
        outbox.removeAll()
        secureTransmissions.removeAll()
        unconfirmedNostrMessages.removeAll()
        inFlightNostrPublishes.removeAll()
        pendingFavoriteNotifications.removeAll()
        bridgeDepositsInFlight.removeAll()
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
    @discardableResult
    func sendReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) -> Bool {
        let transport = transports.first { isTransportAllowed($0) && $0.isPeerReachable(peerID) && $0.canDeliverSecurely(to: peerID) }
            ?? connectedTransport(for: peerID)
            ?? transports.first { isTransportAllowed($0) && $0.isPeerReachable(peerID) && $0.canDeliverPromptly(to: peerID) }
        if let transport {
            SecureLogger.debug("Routing READ ack via \(type(of: transport)) to \(peerID.id.prefix(8))… id=\(receipt.originalMessageID.prefix(8))…", category: .routing)
            transport.sendReadReceipt(receipt, to: peerID)
            return true
        } else if !transports.isEmpty {
            SecureLogger.debug("No reachable transport for READ ack to \(peerID.id.prefix(8))… — leaving unsent for retry", category: .routing)
        }
        return false
    }

    func cancelPendingFavoriteNotification(for peerID: PeerID) {
        _ = clearPendingFavoriteNotification(for: peerID)
    }

    func clearPendingFavoriteNotifications() {
        pendingFavoriteNotifications.removeAll()
    }

    func sendFavoriteNotification(to peerID: PeerID, isFavorite: Bool) {
        let currentSenderPubkeyHex = nostrTransport?.currentFavoriteNotificationSenderPubkeyHex()
        let liveNpub = nostrTransport?.favoriteNotificationNpub(for: peerID)
        if isFavoriteRecipientBlocked?(peerID, liveNpub) == true {
            _ = clearPendingFavoriteNotification(for: peerID)
            return
        }
        if deliverFavoriteNotificationIfLive(
            to: peerID,
            isFavorite: isFavorite,
            expectedSenderPubkeyHex: currentSenderPubkeyHex
        ) {
            _ = clearPendingFavoriteNotification(for: peerID)
            return
        }
        // No live BLE or Nostr relay path right now: retain the latest toggle
        // (along with any snapshotted Nostr npub) so mutual-favorite sync
        // finishes automatically on reconnect instead of silently leaving the
        // relationship stuck one-sided.
        let preservedNpub = clearPendingFavoriteNotification(
            for: peerID,
            preservingNpubForSender: currentSenderPubkeyHex
        )
        let cachedNostrNpub = liveNpub ?? preservedNpub
        if isFavoriteRecipientBlocked?(peerID, cachedNostrNpub) == true {
            return
        }
        pendingFavoriteNotifications[peerID] = PendingFavoriteNotification(
            isFavorite: isFavorite,
            cachedNostrNpub: cachedNostrNpub,
            senderNostrPubkeyHex: currentSenderPubkeyHex
        )
        SecureLogger.debug("Queued FAVORITE(\(isFavorite)) for \(peerID.id.prefix(8))… until reconnect", category: .routing)
    }

    private func deliverFavoriteNotificationIfLive(
        to peerID: PeerID,
        isFavorite: Bool,
        cachedNostrNpub: String? = nil,
        expectedSenderPubkeyHex: String? = nil
    ) -> Bool {
        if isFavoriteRecipientBlocked?(peerID, cachedNostrNpub) == true {
            return false
        }
        if let transport = connectedTransport(for: peerID) {
            transport.sendFavoriteNotification(to: peerID, isFavorite: isFavorite)
            return true
        }
        if let transport = transports.first(where: {
            $0 !== nostrTransport && $0.isPeerReachable(peerID) && $0.canDeliverPromptly(to: peerID)
        }) {
            transport.sendFavoriteNotification(to: peerID, isFavorite: isFavorite)
            return true
        }
        if (isNostrDeliveryAllowed?() ?? true), let nostr = nostrTransport, nostr.hasConnectedDMRelay {
            let canSendLive = nostr.canSendFavoriteNotification(to: peerID)
            let liveNpub = nostr.favoriteNotificationNpub(for: peerID)
            let fallbackNpub = FavoritesPersistenceService.normalizeNostrNpub(cachedNostrNpub)
            let resolvedNpub = liveNpub ?? fallbackNpub
            if isFavoriteRecipientBlocked?(peerID, resolvedNpub) == true {
                return false
            }
            if let fallbackNpub, fallbackNpub != resolvedNpub,
               isFavoriteRecipientBlocked?(peerID, fallbackNpub) == true {
                return false
            }
            if canSendLive || liveNpub != nil || fallbackNpub != nil {
                // One-sided relationships aren't Nostr-reachable for normal DMs,
                // but still need [FAVORITED]/[UNFAVORITED] routed over Nostr.
                nostr.sendFavoriteNotification(
                    to: peerID,
                    isFavorite: isFavorite,
                    recipientNpubOverride: canSendLive ? nil : resolvedNpub,
                    expectedSenderPubkeyHex: expectedSenderPubkeyHex
                )
                return true
            }
        }
        return false
    }

    @discardableResult
    private func clearPendingFavoriteNotification(
        for peerID: PeerID,
        preservingNpubForSender expectedSenderPubkeyHex: String? = nil
    ) -> String? {
        let short = peerID.toShort()
        var preservedNpub: String?
        if let existing = pendingFavoriteNotifications[peerID],
           existing.senderNostrPubkeyHex == expectedSenderPubkeyHex {
            preservedNpub = existing.cachedNostrNpub
        }
        for key in Array(pendingFavoriteNotifications.keys) where key == peerID || key.toShort() == short {
            if let removed = pendingFavoriteNotifications.removeValue(forKey: key),
               preservedNpub == nil,
               removed.senderNostrPubkeyHex == expectedSenderPubkeyHex {
                preservedNpub = removed.cachedNostrNpub
            }
        }
        return preservedNpub
    }

    private func flushPendingFavoriteNotifications(for peerID: PeerID? = nil) {
        guard !pendingFavoriteNotifications.isEmpty else { return }
        let currentSenderPubkeyHex = nostrTransport?.currentFavoriteNotificationSenderPubkeyHex()
        let targetShort = peerID?.toShort()
        let candidates = pendingFavoriteNotifications.filter { key, _ in
            guard let peerID, let targetShort else { return true }
            return key == peerID || key.toShort() == targetShort
        }
        for (storedPeerID, pending) in candidates {
            if let expectedSender = pending.senderNostrPubkeyHex,
               currentSenderPubkeyHex != expectedSender {
                if currentSenderPubkeyHex != nil {
                    _ = clearPendingFavoriteNotification(for: storedPeerID)
                    SecureLogger.warning("Dropped queued FAVORITE(\(pending.isFavorite)) for \(storedPeerID.id.prefix(8))… after identity change", category: .routing)
                }
                continue
            }
            let liveNpub = (peerID.flatMap { nostrTransport?.favoriteNotificationNpub(for: $0) })
                ?? nostrTransport?.favoriteNotificationNpub(for: storedPeerID)
            let candidateNpubs = [liveNpub, pending.cachedNostrNpub].compactMap { $0 }
            let isBlocked: Bool = {
                if isFavoriteRecipientBlocked?(storedPeerID, liveNpub ?? pending.cachedNostrNpub) == true {
                    return true
                }
                if let peerID, isFavoriteRecipientBlocked?(peerID, liveNpub ?? pending.cachedNostrNpub) == true {
                    return true
                }
                for npub in candidateNpubs {
                    if isFavoriteRecipientBlocked?(storedPeerID, npub) == true {
                        return true
                    }
                    if let peerID, isFavoriteRecipientBlocked?(peerID, npub) == true {
                        return true
                    }
                }
                return false
            }()
            if isBlocked {
                _ = clearPendingFavoriteNotification(for: storedPeerID)
                SecureLogger.debug("Dropped queued FAVORITE(\(pending.isFavorite)) for blocked peer \(storedPeerID.id.prefix(8))…", category: .routing)
                continue
            }
            let delivered = (peerID != nil && deliverFavoriteNotificationIfLive(
                to: peerID!,
                isFavorite: pending.isFavorite,
                cachedNostrNpub: pending.cachedNostrNpub,
                expectedSenderPubkeyHex: pending.senderNostrPubkeyHex
            )) || deliverFavoriteNotificationIfLive(
                to: storedPeerID,
                isFavorite: pending.isFavorite,
                cachedNostrNpub: pending.cachedNostrNpub,
                expectedSenderPubkeyHex: pending.senderNostrPubkeyHex
            )
            if delivered {
                _ = clearPendingFavoriteNotification(for: storedPeerID)
                SecureLogger.debug("Flushed queued FAVORITE(\(pending.isFavorite)) for \(storedPeerID.id.prefix(8))…", category: .routing)
            }
        }
    }

    private func canTransmit(
        _ message: QueuedMessage,
        for peerID: PeerID,
        using transport: Transport,
        to sendPeerID: PeerID
    ) -> Bool {
        guard canTransportCarry(transport, content: message.content) else { return false }
        guard let nostr = transport as? NostrTransport else { return true }
        guard isTransportAllowed(nostr) else { return false }
        let key = PeerMessageKey(peerID: peerID, messageID: message.messageID)
        guard inFlightNostrPublishes[key] == nil else { return false }
        if let acceptedNpub = message.acceptedNostrRecipientNpub {
            guard let currentNpub = nostr.resolveRecipientNpub(for: sendPeerID) else { return false }
            return currentNpub != acceptedNpub
        }
        return true
    }

    private func transmit(_ message: QueuedMessage, for peerID: PeerID, using transport: Transport, to sendPeerID: PeerID) {
        guard let nostr = transport as? NostrTransport else {
            transport.sendPrivateMessage(message.content, to: sendPeerID, recipientNickname: message.nickname, messageID: message.messageID)
            return
        }
        guard let retained = queuedMessage(message.messageID, for: peerID),
              canTransmit(retained, for: peerID, using: nostr, to: sendPeerID) else { return }
        let key = PeerMessageKey(peerID: peerID, messageID: message.messageID)
        let token = UUID()
        inFlightNostrPublishes[key] = token
        unconfirmedNostrMessages.remove(key)
        nostr.sendPrivateMessageConfirmed(message.content, to: sendPeerID, messageID: message.messageID, timestamp: retained.timestamp) { [weak self] accepted, receiptNpub in
            guard let self, self.inFlightNostrPublishes[key] == token else { return }
            self.inFlightNostrPublishes.removeValue(forKey: key)
            guard accepted else {
                self.unconfirmedNostrMessages.insert(key)
                if nostr.hasConnectedDMRelay {
                    self.scheduleNostrRetryIfNeeded()
                }
                return
            }
            if let receiptNpub {
                guard let index = self.outbox[peerID]?.firstIndex(where: { $0.messageID == message.messageID }) else { return }
                self.outbox[peerID]?[index].acceptedNostrRecipientNpub = receiptNpub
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
        if onRelayReconnect { flushPendingFavoriteNotifications() }
        let currentDate = now()
        var outboxChanged = false
        for (peerID, queue) in outbox {
            guard nostr.isPeerReachable(peerID) && nostr.canDeliverPromptly(to: peerID) else { continue }
            for message in queue {
                let key = PeerMessageKey(peerID: peerID, messageID: message.messageID)
                guard connectedFailoverTasks[key] == nil,
                      (onRelayReconnect || unconfirmedNostrMessages.contains(key) || message.sendAttempts == 0),
                      canTransmit(message, for: peerID, using: nostr, to: peerID) else { continue }
                guard queuedMessage(message.messageID, for: peerID) != nil else { continue }
                if dropIfExpiredOrAtAttemptCap(message, for: peerID, now: currentDate, enforceAttemptCap: true) {
                    outboxChanged = true
                    continue
                }
                SecureLogger.debug(
                    "Retry unconfirmed Nostr PM for \(peerID.id.prefix(8))… id=\(message.messageID.prefix(8))…",
                    category: .routing
                )
                transmit(message, for: peerID, using: nostr, to: peerID)
                outboxChanged = incrementSendAttemptsIfQueued(message.messageID, for: peerID) || outboxChanged
            }
        }
        if outboxChanged {
            persistOutbox()
        }
    }

    private func scheduleNostrRetryIfNeeded(delaySeconds: TimeInterval = 15) {
        guard nostrRetryTask == nil, !unconfirmedNostrMessages.isEmpty else { return }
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
    /// undecryptable remotely. Normal pre-handshake sends are intentionally
    /// absent from `secureTransmissions` because BLE already queues
    /// and drains them when authentication completes.
    private struct MergedOutboxEntry {
        let peerID: PeerID
        let message: QueuedMessage
        let aliasOrder: Int
        let queueOrder: Int
    }

    private func expandedOutboxAliases(for peerIDAliases: [PeerID]) -> [PeerID] {
        var expanded: [PeerID] = []
        var seen = Set<PeerID>()
        for alias in peerIDAliases {
            for candidateAlias in outboxAliases(for: alias) where seen.insert(candidateAlias).inserted {
                expanded.append(candidateAlias)
            }
        }
        return expanded
    }

    /// Merges queued messages across all `aliases` into a single chronological
    /// stream so reconnect, failover, and auth-retry never reorder DMs split
    /// across ephemeral 16-hex and stable 64-hex keys.
    private func mergedOutboxEntries(
        for aliases: [PeerID],
        where predicate: (PeerID, QueuedMessage) -> Bool = { _, _ in true }
    ) -> [MergedOutboxEntry] {
        var entries: [MergedOutboxEntry] = []
        for (aliasOrder, alias) in aliases.enumerated() {
            guard let queued = outbox[alias], !queued.isEmpty else { continue }
            for (queueOrder, message) in queued.enumerated() where predicate(alias, message) {
                entries.append(MergedOutboxEntry(
                    peerID: alias,
                    message: message,
                    aliasOrder: aliasOrder,
                    queueOrder: queueOrder
                ))
            }
        }
        entries.sort { lhs, rhs in
            if lhs.message.timestamp != rhs.message.timestamp {
                return lhs.message.timestamp < rhs.message.timestamp
            }
            if lhs.aliasOrder != rhs.aliasOrder {
                return lhs.aliasOrder < rhs.aliasOrder
            }
            if lhs.queueOrder != rhs.queueOrder {
                return lhs.queueOrder < rhs.queueOrder
            }
            return lhs.message.messageID < rhs.message.messageID
        }
        return entries
    }

    func retrySecurePrivateMessagesAfterAuthentication(for peerIDAliases: [PeerID]) {
        var retriedMessageIDs = Set<String>()
        var outboxChanged = false
        let currentDate = now()

        let expandedAliases = expandedOutboxAliases(for: peerIDAliases)
        let candidates = mergedOutboxEntries(for: expandedAliases) { peerID, message in
            let key = PeerMessageKey(peerID: peerID, messageID: message.messageID)
            // Retry messages sent over a now-replaced secure session, plus
            // offline-queued messages (sendAttempts == 0) that BLE never
            // received before authentication. Connected pre-handshake sends
            // have sendAttempts == 1 and are not in secureTransmissions;
            // BLE drains those itself.
            return secureTransmissions.contains(key) || message.sendAttempts == 0
        }

        for candidate in candidates {
            let peerID = candidate.peerID
            let message = candidate.message
            let key = PeerMessageKey(peerID: peerID, messageID: message.messageID)
            guard retriedMessageIDs.insert(message.messageID).inserted,
                  secureTransmissions.contains(key) || message.sendAttempts == 0,
                  queuedMessage(message.messageID, for: peerID) != nil,
                  let (transport, sendPeerID) = secureDeliveryRoute(
                      for: peerID,
                      fallbackAliases: peerIDAliases,
                      content: message.content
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
            secureTransmissions.insert(key)
            transmit(message, for: peerID, using: transport, to: sendPeerID)
            onMessageSent?(message.messageID, peerID)
            if queuedMessage(message.messageID, for: peerID) != nil {
                scheduleConnectedFailoverIfNeeded(messageID: message.messageID, for: peerID, excluding: transport)
            }
            outboxChanged = incrementSendAttemptsIfQueued(message.messageID, for: peerID) || outboxChanged
        }

        if outboxChanged {
            persistOutbox()
        }
    }

    /// Returns all outbox keys representing the same peer as `peerID` (exact
    /// match first, followed by any 16-hex/64-hex alias sharing `toShort()`).
    private func outboxAliases(for peerID: PeerID) -> [PeerID] {
        let targetShort = peerID.toShort()
        var matched: [PeerID] = []
        if outbox[peerID] != nil {
            matched.append(peerID)
        }
        let otherAliases = outbox.keys
            .filter { $0 != peerID && $0.toShort() == targetShort }
            .sorted()
        matched.append(contentsOf: otherAliases)
        return matched
    }

    private func secureDeliveryRoute(
        for outboxPeerID: PeerID,
        fallbackAliases: [PeerID],
        content: String
    ) -> (transport: Transport, sendPeerID: PeerID)? {
        if let transport = connectedTransport(for: outboxPeerID, content: content),
           transport.canDeliverSecurely(to: outboxPeerID) {
            return (transport, outboxPeerID)
        }
        for alias in fallbackAliases where alias != outboxPeerID && alias.toShort() == outboxPeerID.toShort() {
            if let transport = connectedTransport(for: alias, content: content),
               transport.canDeliverSecurely(to: alias) {
                return (transport, alias)
            }
        }
        return nil
    }

    func flushOutbox(for peerID: PeerID) {
        flushPendingFavoriteNotifications(for: peerID)
        let aliases = outboxAliases(for: peerID)
        guard !aliases.isEmpty else { return }
        if aliases.count == 1, let single = aliases.first {
            _ = flushOutbox(for: single, fallbackPeerID: peerID, persist: true)
            return
        }

        let entries = mergedOutboxEntries(for: aliases)
        let currentDate = now()
        var outboxChanged = false
        for entry in entries {
            if flushQueuedMessage(entry.message, for: entry.peerID, fallbackPeerID: peerID, now: currentDate) {
                outboxChanged = true
            }
        }
        if outboxChanged {
            persistOutbox()
        }
    }

    private func flushOutbox(for peerID: PeerID, fallbackPeerID: PeerID? = nil, persist: Bool) -> Bool {
        guard let queued = outbox[peerID], !queued.isEmpty else { return false }
        SecureLogger.debug("Flushing outbox for \(peerID.id.prefix(8))… count=\(queued.count)", category: .routing)

        let currentDate = now()
        var outboxChanged = false

        for message in queued {
            if flushQueuedMessage(message, for: peerID, fallbackPeerID: fallbackPeerID, now: currentDate) {
                outboxChanged = true
            }
        }

        if persist && outboxChanged {
            persistOutbox()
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
        guard queuedMessage(message.messageID, for: peerID) != nil else { return false }

        // Skip expired messages (TTL exceeded)
        if dropIfExpiredOrAtAttemptCap(message, for: peerID, now: now, enforceAttemptCap: false) {
            return true
        }

        let key = PeerMessageKey(peerID: peerID, messageID: message.messageID)
        if let (transport, sendPeerID) = connectedSecureTarget(
            for: peerID,
            fallbackPeerID: fallbackPeerID,
            content: message.content
        ) {
            // Bound actual secure transmissions for peers that never ack.
            if dropIfExpiredOrAtAttemptCap(message, for: peerID, now: now, enforceAttemptCap: true) {
                return true
            }
            SecureLogger.debug("Outbox -> \(type(of: transport)) (connected) for \(peerID.id.prefix(8))… id=\(message.messageID.prefix(8))…", category: .routing)
            secureTransmissions.insert(key)
            transport.sendPrivateMessage(message.content, to: sendPeerID, recipientNickname: message.nickname, messageID: message.messageID)
            onMessageSent?(message.messageID, peerID)
            scheduleConnectedFailoverIfNeeded(messageID: message.messageID, for: peerID, excluding: transport)
            return incrementSendAttemptsIfQueued(message.messageID, for: peerID)
        }

        if let (transport, sendPeerID) = connectedTarget(
            for: peerID,
            fallbackPeerID: fallbackPeerID,
            content: message.content
        ) {
            // Connected without a secure session: send over the live link
            // without burning the attempt cap (bounded by 24h TTL + FIFO cap).
            // Mark an unsent (0-attempt) entry as handed off to BLE so the
            // subsequent authentication callback does not duplicate it.
            SecureLogger.debug("Outbox -> \(type(of: transport)) (connected, no secure session) for \(peerID.id.prefix(8))… id=\(message.messageID.prefix(8))…", category: .routing)
            secureTransmissions.remove(key)
            transport.sendPrivateMessage(message.content, to: sendPeerID, recipientNickname: message.nickname, messageID: message.messageID)
            onMessageSent?(message.messageID, peerID)
            scheduleConnectedFailoverIfNeeded(
                messageID: message.messageID,
                for: peerID,
                excluding: transport,
                handshakePeerID: sendPeerID
            )
            return markPreHandshakeHandoffIfUnsent(message.messageID, for: peerID)
        }

        let targets = promptReachableTargets(for: peerID, fallbackPeerID: fallbackPeerID)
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
        if !(transport is NostrTransport) {
            onMessageSent?(message.messageID, peerID)
        }
        scheduleConnectedFailoverIfNeeded(messageID: message.messageID, for: peerID, excluding: transport)
        return incrementSendAttemptsIfQueued(message.messageID, for: peerID)
    }

    /// Immediately fails over unacked retained messages for a peer whose
    /// transport just disconnected (e.g. BLE peer walked out of range) to any
    /// alternate transport that can deliver promptly (e.g. live Nostr relays).
    func failOverOutbox(for peerIDAliases: [PeerID], excluding disconnectedTransport: Transport) {
        let expandedAliases = expandedOutboxAliases(for: peerIDAliases)
        guard !expandedAliases.isEmpty else { return }

        let entries = mergedOutboxEntries(for: expandedAliases)
        guard !entries.isEmpty else { return }

        let currentDate = now()
        var sentMessageIDs = Set<String>()
        var outboxChanged = false
        for entry in entries {
            let peerID = entry.peerID
            let message = entry.message
            guard sentMessageIDs.insert(message.messageID).inserted,
                  queuedMessage(message.messageID, for: peerID) != nil else {
                continue
            }
            let targets = alternatePromptTargets(
                for: peerID,
                fallbackAliases: peerIDAliases,
                excluding: disconnectedTransport
            ).filter { canTransmit(message, for: peerID, using: $0.0, to: $0.1) }
            guard !targets.isEmpty else { continue }

            if dropIfExpiredOrAtAttemptCap(message, for: peerID, now: currentDate, enforceAttemptCap: true) {
                outboxChanged = true
                continue
            }
            let key = PeerMessageKey(peerID: peerID, messageID: message.messageID)
            secureTransmissions.remove(key)
            connectedFailoverTasks.removeValue(forKey: key)?.cancel()
            let nonNostrDelivered = targets.contains { !($0.0 is NostrTransport) }
            for (transport, sendPeerID) in targets {
                SecureLogger.debug(
                    "Failover -> \(type(of: transport)) after disconnect for \(peerID.id.prefix(8))… id=\(message.messageID.prefix(8))…",
                    category: .routing
                )
                transmit(message, for: peerID, using: transport, to: sendPeerID)
            }
            if nonNostrDelivered {
                onMessageSent?(message.messageID, peerID)
            }
            outboxChanged = incrementSendAttemptsIfQueued(message.messageID, for: peerID) || outboxChanged
        }

        if outboxChanged {
            persistOutbox()
        }
    }

    /// Schedules a bounded failover check after sending a PM over a connected
    /// or mesh-reachable non-Nostr transport (e.g. BLE). If no delivery/read ACK clears the
    /// retained entry before `connectedTransportFailoverDelaySeconds`, the same
    /// message ID fails over to any live alternate prompt transport (such as
    /// Nostr relays) instead of stalling on a half-dead BLE link. A send made
    /// before the Noise session existed (`handshakePeerID`) waits
    /// `handshakeFailoverGraceSeconds` more if that handshake still runs then.
    private func scheduleConnectedFailoverIfNeeded(
        messageID: String,
        for peerID: PeerID,
        excluding transport: Transport,
        handshakePeerID: PeerID? = nil
    ) {
        // A newer send replaces an older timer, even a Nostr send that arms
        // none; otherwise a stale mesh timer sends the same DM to Nostr again.
        let key = PeerMessageKey(peerID: peerID, messageID: messageID)
        connectedFailoverTasks.removeValue(forKey: key)?.cancel()
        guard !(transport is NostrTransport),
              transports.contains(where: { $0 !== transport }) else {
            return
        }
        let delayNs = UInt64(connectedTransportFailoverDelaySeconds * 1_000_000_000)
        let graceNs = UInt64(handshakeFailoverGraceSeconds * 1_000_000_000)
        connectedFailoverTasks[key] = Task { @MainActor [weak self, weak transport] in
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            // A send made before the Noise session existed, checked once at
            // the deadline: if the handshake still runs, a lost message is
            // retried within the grace, so wait once more. If our side already
            // finished it, a missing ack means the peer cannot read this copy.
            // BLE keys Noise sessions by the short wire ID.
            let handshakeRunning: Bool = {
                guard let handshakePeerID, let transport else { return false }
                if case .handshaking = transport.getNoiseSessionState(for: handshakePeerID.toShort()) {
                    return true
                }
                return false
            }()
            if handshakeRunning, graceNs > 0, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: graceNs)
            }
            guard !Task.isCancelled, let self, let transport else { return }
            self.connectedFailoverTasks.removeValue(forKey: key)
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
        guard let message = queuedMessage(messageID, for: peerID) else { return }
        let aliases = outboxAliases(for: peerID)
        let targets = alternatePromptTargets(
            for: peerID,
            fallbackAliases: aliases,
            excluding: staleTransport
        ).filter { canTransmit(message, for: peerID, using: $0.0, to: $0.1) }
        guard !targets.isEmpty else { return }

        if dropIfExpiredOrAtAttemptCap(message, for: peerID, now: now(), enforceAttemptCap: true) {
            persistOutbox()
            return
        }
        let key = PeerMessageKey(peerID: peerID, messageID: messageID)
        secureTransmissions.remove(key)
        connectedFailoverTasks.removeValue(forKey: key)?.cancel()
        let nonNostrDelivered = targets.contains { !($0.0 is NostrTransport) }
        for (transport, sendPeerID) in targets {
            SecureLogger.info(
                "Unacked failover -> \(type(of: transport)) after silent \(type(of: staleTransport)) for \(peerID.id.prefix(8))… id=\(messageID.prefix(8))…",
                category: .routing
            )
            transmit(message, for: peerID, using: transport, to: sendPeerID)
        }
        if nonNostrDelivered {
            onMessageSent?(messageID, peerID)
        }
        if incrementSendAttemptsIfQueued(messageID, for: peerID) {
            persistOutbox()
        }
    }

    private func connectedSecureTarget(
        for peerID: PeerID,
        fallbackPeerID: PeerID?,
        content: String
    ) -> (Transport, PeerID)? {
        if let transport = connectedTransport(for: peerID, content: content), transport.canDeliverSecurely(to: peerID) {
            return (transport, peerID)
        }
        if let fallbackPeerID, fallbackPeerID != peerID,
           let transport = connectedTransport(for: fallbackPeerID, content: content), transport.canDeliverSecurely(to: fallbackPeerID) {
            return (transport, fallbackPeerID)
        }
        return nil
    }

    private func connectedTarget(
        for peerID: PeerID,
        fallbackPeerID: PeerID?,
        content: String
    ) -> (Transport, PeerID)? {
        if let transport = connectedTransport(for: peerID, content: content) {
            return (transport, peerID)
        }
        if let fallbackPeerID, fallbackPeerID != peerID,
           let transport = connectedTransport(for: fallbackPeerID, content: content) {
            return (transport, fallbackPeerID)
        }
        return nil
    }

    private func promptReachableTargets(
        for peerID: PeerID,
        fallbackPeerID: PeerID?
    ) -> [(Transport, PeerID)] {
        var targets: [(Transport, PeerID)] = []
        for transport in transports where isTransportAllowed(transport) {
            if transport.isPeerReachable(peerID) && transport.canDeliverPromptly(to: peerID) {
                targets.append((transport, peerID))
            } else if let fallbackPeerID, fallbackPeerID != peerID,
                      transport.isPeerReachable(fallbackPeerID) && transport.canDeliverPromptly(to: fallbackPeerID) {
                targets.append((transport, fallbackPeerID))
            }
        }
        return targets
    }

    private func alternatePromptTargets(
        for peerID: PeerID,
        fallbackAliases: [PeerID],
        excluding disconnectedTransport: Transport
    ) -> [(Transport, PeerID)] {
        var targets: [(Transport, PeerID)] = []
        for transport in transports where transport !== disconnectedTransport && isTransportAllowed(transport) {
            if transport.isPeerConnected(peerID) || (transport.isPeerReachable(peerID) && transport.canDeliverPromptly(to: peerID)) {
                targets.append((transport, peerID))
                continue
            }
            for alias in fallbackAliases where alias != peerID && alias.toShort() == peerID.toShort() {
                if transport.isPeerConnected(alias) || (transport.isPeerReachable(alias) && transport.canDeliverPromptly(to: alias)) {
                    targets.append((transport, alias))
                    break
                }
            }
        }
        return targets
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
            if removeQueuedMessage(message.messageID, for: peerID) {
                dropMessage(message, for: peerID)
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
        if removeQueuedMessage(message.messageID, for: peerID) {
            dropMessage(message, for: peerID)
            return true
        }
        return false
    }

    func flushAllOutbox() {
        flushPendingFavoriteNotifications()
        var anyChanged = false
        for key in Array(outbox.keys) {
            if flushOutbox(for: key, persist: false) {
                anyChanged = true
            }
        }
        if anyChanged {
            persistOutbox()
        }
    }

    /// Periodically clean up expired messages from all outboxes
    func cleanupExpiredMessages() {
        let now = now()
        var droppedAny = false
        for peerID in Array(outbox.keys) {
            var expiredMessages: [QueuedMessage] = []
            outbox[peerID]?.removeAll { message in
                guard now.timeIntervalSince(message.timestamp) > Self.messageTTLSeconds else { return false }
                expiredMessages.append(message)
                return true
            }
            if outbox[peerID]?.isEmpty == true {
                outbox.removeValue(forKey: peerID)
            }
            for message in expiredMessages {
                SecureLogger.debug("⏰ Expired queued message for \(peerID.id.prefix(8))… id=\(message.messageID.prefix(8))…", category: .routing)
                dropMessage(message, for: peerID)
                droppedAny = true
            }
        }
        if droppedAny {
            persistOutbox()
        }
    }
}
