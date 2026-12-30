import BitLogger
import Combine
import Foundation
import Observation

/// Dependencies for location notes, allowing tests to stub relay/identity behavior.

/// Persistent location notes and Place Feed (Nostr kind 1 posts/NIP-10 replies
/// + kind 7 NIP-25 reactions) scoped to a geohash and its 8 immediate neighbors.
@Observable
@MainActor
final class LocationNotesManager {
    enum State: Equatable {
        case idle
        case loading
        /// The initial fetch timed out with zero target relays connected
        /// (usually Tor still bootstrapping): not "empty", just not there
        /// yet. Retries automatically once a relay comes up.
        case connecting
        case ready
        case noRelays
    }

    struct Note: Identifiable, Equatable {
        let id: String
        let pubkey: String
        let content: String
        let createdAt: Date
        let nickname: String?
        /// The matched `g` tag: the cell the note was posted to, which can be
        /// a neighbor of the subscribed geohash.
        let geohash: String
        /// NIP-40 expiration, when the note carries one (dead drops do).
        let expiresAt: Date?
        /// Carries a `["t","urgent"]` tag (parity with urgent board posts).
        let isUrgent: Bool
        /// NIP-10 thread root event ID when this note is a reply; nil for top-level posts.
        let rootEventID: String?
        /// NIP-10 direct parent event ID when replying to a reply; nil for root posts or direct replies to root.
        let replyToEventID: String?
        /// Validated NIP-13 proof-of-work difficulty (leading zero bits committed and met).
        let powDifficulty: Int
        /// Carries `["t","teleport"]` when published remotely rather than on-site.
        let isTeleported: Bool
        /// Validated NIP-92 `imeta` Blossom media attachments (HTTPS + SHA-256).
        let attachments: [NostrProtocol.MediaAttachment]

        init(
            id: String,
            pubkey: String,
            content: String,
            createdAt: Date,
            nickname: String?,
            geohash: String,
            expiresAt: Date? = nil,
            isUrgent: Bool = false,
            rootEventID: String? = nil,
            replyToEventID: String? = nil,
            powDifficulty: Int = 0,
            isTeleported: Bool = false,
            attachments: [NostrProtocol.MediaAttachment] = []
        ) {
            self.id = id
            self.pubkey = pubkey
            self.content = content
            self.createdAt = createdAt
            self.nickname = nickname
            self.geohash = geohash
            self.expiresAt = expiresAt.flatMap { $0.timeIntervalSince1970.isFinite ? $0 : nil }
            self.isUrgent = isUrgent
            self.rootEventID = rootEventID?.lowercased()
            let normalizedReply = replyToEventID?.lowercased()
            self.replyToEventID = (normalizedReply == self.rootEventID) ? nil : normalizedReply
            self.powDifficulty = max(0, powDifficulty)
            self.isTeleported = isTeleported
            self.attachments = attachments
        }

        var authorSuffix: String { String(pubkey.suffix(4)) }
        var shortAuthorName: String { nickname?.trimmedOrNilIfEmpty ?? "anon" }
        var hasVerifiedPoW: Bool { powDifficulty >= NostrProtocol.verifiedPoWThresholdBits }

        var displayName: String {
            let suffix = authorSuffix
            if let nick = nickname?.trimmedOrNilIfEmpty {
                return "\(nick)#\(suffix)"
            }
            return "anon#\(suffix)"
        }
    }

    static func reactionTargetKey(targetID: String, emoji: String) -> String {
        "\(targetID)\u{0}\(emoji)"
    }

    /// Top-level posts, newest first.
    var notes: [Note] = []
    /// NIP-10 replies grouped by `rootEventID`, sorted chronologically (oldest -> newest).
    var repliesByRootID: [String: [Note]] = [:]
    /// Aggregated NIP-25 reactions keyed by target event ID.
    var reactionsByNoteID: [String: [AggregatedReaction]] = [:]
    private(set) var geohash: String
    private(set) var initialLoadComplete: Bool = false
    var state: State = .loading
    var errorMessage: String?
    /// True while an outgoing NIP-13 PoW mining task is running.
    var isSending: Bool = false

    /// Public key of our per-geohash Nostr identity; identifies our own notes and reactions.
    @ObservationIgnored var ownPubkey: String? {
        didSet { ownPubkeyLower = ownPubkey?.lowercased() }
    }
    /// Public key of our persistent primary Nostr identity (when available), so
    /// notes posted under `.publicHandle` are also recognized as ours for delete/highlight.
    @ObservationIgnored var ownPublicPubkey: String? {
        didSet { ownPublicPubkeyLower = ownPublicPubkey?.lowercased() }
    }
    @ObservationIgnored private var ownPubkeyLower: String?
    @ObservationIgnored private var ownPublicPubkeyLower: String?
    @ObservationIgnored private var subscriptionID: String?
    @ObservationIgnored var noteIDs = Set<String>() // O(1) duplicate detection for kind-1 notes & replies
    @ObservationIgnored var liveRootNoteIDs = Set<String>() // O(1) live top-level note IDs
    @ObservationIgnored var liveNoteIDs = Set<String>() // O(1) live top-level + reply IDs
    @ObservationIgnored var reactionEventIDs = Set<String>() // O(1) dedup for kind-7 reactions
    /// targetEventID -> emoji -> Set<authorPubkey>
    @ObservationIgnored var reactionActorsByTarget: [String: [String: Set<String>]] = [:]
    /// targetEventID -> insertion order of emojis for stable UI pills
    @ObservationIgnored var reactionEmojiOrderByTarget: [String: [String]] = [:]
    /// Latest own kind-7 reaction event ID per (target, emoji) key so toggling off can emit NIP-09 delete.
    @ObservationIgnored var ownReactionEventIDs: [String: String] = [:]
    /// Maps kind-7 reaction event ID -> (targetID, emoji, actorPubkey) so inbound NIP-09 deletions can retract reactions.
    @ObservationIgnored var reactionMetaByEventID: [String: (targetID: String, emoji: String, actorPubkey: String)] = [:]
    /// Event IDs retracted by verified NIP-09 kind-5 deletions or local deletes
    /// (prevents out-of-order replay or refresh resurrection).
    @ObservationIgnored var deletedEventIDs = BoundedCache<String, Void>(capacity: maxTrackedDeletions)
    /// NIP-09 kind-5 deletions that arrived before their target kind-1/kind-7
    /// event (normal for descending `created_at` relay backfill): targetID -> deleter pubkeys.
    @ObservationIgnored private var pendingDeletionsByTargetID = BoundedCache<String, Set<String>>(capacity: maxTrackedDeletions)

    /// Whether a Place Feed for this place is on screen. A gateway passes relay
    /// events on to the mesh only for a place the user is viewing. The Home Feed
    /// keeps every saved place open, and passing on all of them would show nearby
    /// peers the list of saved places next to our mesh ID.
    @ObservationIgnored var isBeingViewed = false {
        didSet {
            guard isBeingViewed, !oldValue else { return }
            dropExpiredDeferredEvents()
            let deferred = deferredRelayEvents
            deferredRelayEvents.removeAll()
            for item in deferred {
                dependencies.rebroadcastToMesh(item.event, item.geohash)
            }
        }
    }
    /// Newest relay events that arrived while nobody viewed this place. They go
    /// to the mesh when its Place Feed opens, as they are not fetched again.
    @ObservationIgnored private var deferredRelayEvents: [(event: NostrEvent, geohash: String)] = []
    private static let maxDeferredRelayEvents = 32

    @ObservationIgnored private var directoryUpdateCancellable: AnyCancellable?
    @ObservationIgnored private var networkAvailableCancellable: AnyCancellable?
    @ObservationIgnored nonisolated(unsafe) private var expiryPruneTimer: Timer?
    @ObservationIgnored nonisolated(unsafe) private var connectivityRetryTimer: Timer?

    let dependencies: LocationNotesDependencies
    /// Center geohash + 8 immediate neighbors precomputed once at init.
    private let allGeohashes: [String]
    private let validGeohashes: Set<String>
    let maxNotesInMemory = 500 // Defensive cap (relay limit is 200)
    private let maxRepliesPerThread = 200
    private let maxTrackedReactionEvents = 2_000
    private static let maxTrackedDeletions = 2_000

    /// Short 4-char hex suffix of our unlinkable per-place pubkey, for composer attribution.
    var ownIdentitySuffix: String? {
        ownPubkey.map { String($0.suffix(4)) }
    }

    enum Strings {
        static let noRelays = String(localized: "location_notes.error.no_relays", comment: "Shown when no geo relays are available near the selected location")

        static func failedToSend(_ detail: String) -> String {
            String(
                format: String(localized: "location_notes.error.failed_to_send", comment: "Shown when a location note fails to send"),
                locale: .current,
                detail
            )
        }
    }

    init(geohash: String, dependencies: LocationNotesDependencies = .live) {
        let norm = geohash.lowercased()
        self.geohash = norm
        self.dependencies = dependencies
        let neighbors = Geohash.neighbors(of: norm)
        let all = [norm] + neighbors
        self.allGeohashes = all
        self.validGeohashes = Set(all)
        if !Geohash.isValidGeohash(norm) {
            SecureLogger.warning("LocationNotesManager: invalid geohash '\(norm)' (expected 1-12 valid base32 chars)", category: .nostr)
        }
        let derivedOwn = (try? dependencies.deriveIdentity(norm))?.publicKeyHex.lowercased()
        let derivedPublic = (try? dependencies.publicIdentity())?.publicKeyHex.lowercased()
        ownPubkey = derivedOwn
        ownPubkeyLower = derivedOwn
        ownPublicPubkey = derivedPublic
        ownPublicPubkeyLower = derivedPublic
        subscribe()
        // The relay directory may load after init (remote fetch over Tor);
        // retry automatically instead of staying stuck on "no relays".
        directoryUpdateCancellable = dependencies.relayDirectoryUpdates
            .sink { @Sendable [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.state == .noRelays else { return }
                    self.subscribe()
                }
            }
        networkAvailableCancellable = dependencies.networkBecameAvailable()
            .sink { @Sendable [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.state == .connecting || self.state == .loading else { return }
                    self.refresh()
                }
            }
        // `expiryPruneTimer` is armed lazily in `armExpiryPruneTimerIfNeeded()`
        // only when at least one note/reply carries a NIP-40 `expiresAt` tag.
    }

    private func hasAnyExpiringNote() -> Bool {
        if notes.contains(where: { $0.expiresAt != nil }) { return true }
        for thread in repliesByRootID.values {
            if thread.contains(where: { $0.expiresAt != nil }) { return true }
        }
        return false
    }

    func armExpiryPruneTimerIfNeeded() {
        guard expiryPruneTimer == nil else { return }
        // NIP-40 notes can expire while displayed (a 24h dead drop crossing
        // its boundary); ingest-time filtering alone would keep it visible
        // until the subscription is recreated.
        let pruneTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pruneExpiredNotes()
            }
        }
        pruneTimer.tolerance = 10.0
        expiryPruneTimer = pruneTimer
    }

    private func disarmExpiryPruneTimerIfNoExpiringNotes() {
        guard expiryPruneTimer != nil, !hasAnyExpiringNote() else { return }
        expiryPruneTimer?.invalidate()
        expiryPruneTimer = nil
    }

    deinit {
        MainThreadDeinit.invalidate(expiryPruneTimer)
        MainThreadDeinit.invalidate(connectivityRetryTimer)
        // A live REQ must not outlive its manager: relays would keep
        // streaming events nobody consumes. deinit is nonisolated, so hop to
        // the main actor with just the captured closure and id.
        if let sub = subscriptionID {
            let unsubscribe = dependencies.unsubscribe
            Task { @MainActor in
                unsubscribe(sub)
            }
        }
    }

    // MARK: - Thread & Reaction Queries

    /// Chronological (oldest -> newest) NIP-10 replies for a root post.
    func replies(forRootID rootID: String) -> [Note] {
        repliesByRootID[rootID.lowercased()] ?? []
    }

    func replyCount(forRootID rootID: String) -> Int {
        repliesByRootID[rootID.lowercased()]?.count ?? 0
    }

    func reactions(forNoteID noteID: String) -> [AggregatedReaction] {
        reactionsByNoteID[noteID.lowercased()] ?? []
    }

    func totalReactionCount(forNoteID noteID: String) -> Int {
        reactions(forNoteID: noteID).reduce(0) { $0 + $1.count }
    }

    /// Drops notes and replies whose NIP-40 expiry has passed. Their ids stay in
    /// `noteIDs` so a relay replay cannot resurrect them.
    func pruneExpiredNotes() {
        let now = dependencies.now()
        var evictedTargetIDs: Set<String> = []
        if notes.contains(where: { $0.expiresAt.map { $0 <= now } ?? false }) {
            notes.removeAll { note in
                if let expiresAt = note.expiresAt, expiresAt <= now {
                    let normalized = note.id.lowercased()
                    evictedTargetIDs.insert(normalized)
                    liveRootNoteIDs.remove(note.id)
                    liveNoteIDs.remove(note.id)
                    return true
                }
                return false
            }
        }
        var updatedReplies = repliesByRootID
        var repliesChanged = false
        for (rootID, thread) in repliesByRootID {
            if evictedTargetIDs.contains(rootID.lowercased()) {
                for reply in thread {
                    evictedTargetIDs.insert(reply.id.lowercased())
                    liveNoteIDs.remove(reply.id)
                }
                updatedReplies.removeValue(forKey: rootID)
                repliesChanged = true
                continue
            }
            if thread.contains(where: { $0.expiresAt.map { $0 <= now } ?? false }) {
                var remaining: [Note] = []
                remaining.reserveCapacity(thread.count)
                for reply in thread {
                    if let expiresAt = reply.expiresAt, expiresAt <= now {
                        evictedTargetIDs.insert(reply.id.lowercased())
                        liveNoteIDs.remove(reply.id)
                    } else {
                        remaining.append(reply)
                    }
                }
                if remaining.isEmpty {
                    updatedReplies.removeValue(forKey: rootID)
                } else {
                    updatedReplies[rootID] = remaining
                }
                repliesChanged = true
            }
        }
        if repliesChanged {
            repliesByRootID = updatedReplies
        }
        disarmExpiryPruneTimerIfNoExpiringNotes()
        pruneReactionState(forEvictedTargetIDs: evictedTargetIDs)
    }

    func refresh() {
        if let sub = subscriptionID {
            dependencies.unsubscribe(sub)
            subscriptionID = nil
        }
        expiryPruneTimer?.invalidate()
        expiryPruneTimer = nil
        // Set loading state before clearing to prevent empty state flicker
        state = .loading
        initialLoadComplete = false
        errorMessage = nil
        notes.removeAll()
        repliesByRootID.removeAll()
        reactionsByNoteID.removeAll()
        noteIDs.removeAll()
        liveRootNoteIDs.removeAll()
        liveNoteIDs.removeAll()
        nextReactionOrphanSweepAt = Self.maxTrackedReactionTargets
        nextReplyOrphanSweepAt = Self.maxTrackedReplyThreads
        reactionEventIDs.removeAll()
        reactionActorsByTarget.removeAll()
        reactionEmojiOrderByTarget.removeAll()
        ownReactionEventIDs.removeAll()
        reactionMetaByEventID.removeAll()
        deferredRelayEvents.removeAll()
        subscribe()
    }

    func clearError() {
        errorMessage = nil
    }

    private func subscribe() {
        state = .loading
        errorMessage = nil
        connectivityRetryTimer?.invalidate()
        connectivityRetryTimer = nil
        if let sub = subscriptionID {
            dependencies.unsubscribe(sub)
            subscriptionID = nil
        }
        // Opaque subscription ID avoids duplicating the geohash in NIP-01 REQ IDs.
        let subID = "notes-\(UUID().uuidString.prefix(12).lowercased())"
        let relays = dependencies.relayLookup(geohash, TransportConfig.nostrGeoRelayCount)
        guard !relays.isEmpty else {
            subscriptionID = nil
            initialLoadComplete = true
            state = .noRelays
            errorMessage = Strings.noRelays
            SecureLogger.warning("LocationNotesManager: no geo relays for geohash=\(geohash)", category: .nostr)
            return
        }

        subscriptionID = subID
        initialLoadComplete = false

        // Subscribe to center + 8 neighbors (± 1 grid) for kind-1 notes/replies
        // and kind-7 NIP-25 reactions in one REQ to preserve Tor socket budget.
        let filter = NostrFilter.geohashFeed(allGeohashes, since: nil, limit: 200)
        let validGeohashes = self.validGeohashes

        dependencies.subscribe(filter, subID, relays, { [weak self] event in
            guard let self, self.subscriptionID == subID else { return }
            self.ingestInboundEvent(event, validGeohashes: validGeohashes, fromGateway: false)
        }, { [weak self] in
            guard let self, self.subscriptionID == subID else { return }
            self.initialLoadComplete = true
            guard self.state != .noRelays else { return }
            // EOSE with no data and zero connected target relays means the
            // 10s fallback fired while Tor was still warming up — showing
            // "no notes" would be a lie. Wait visibly and retry.
            if self.notes.isEmpty, !self.dependencies.anyRelayConnected(relays) {
                self.state = .connecting
                self.scheduleConnectivityRetry(relays: relays)
            } else if self.state != .ready {
                self.state = .ready
            }
        })
    }

    /// Injects a Schnorr-verified kind-1 or kind-7 event carried over BLE by a
    /// nearby Gateway peer. Never re-broadcasts back to the mesh (loop rule 1).
    func ingestCarriedEvent(_ event: NostrEvent) {
        ingestInboundEvent(event, validGeohashes: validGeohashes, fromGateway: true)
    }

    private func ingestInboundEvent(_ event: NostrEvent, validGeohashes: Set<String>, fromGateway: Bool) {
        switch event.kind {
        case NostrProtocol.EventKind.textNote.rawValue:
            if let matchedGeohash = ingestTextNote(event, validGeohashes: validGeohashes), !fromGateway {
                passToMesh(event, geohash: matchedGeohash)
            }
        case NostrProtocol.EventKind.reaction.rawValue:
            if let matchedGeohash = ingestReaction(event, validGeohashes: validGeohashes), !fromGateway {
                passToMesh(event, geohash: matchedGeohash)
            }
        case NostrProtocol.EventKind.deletion.rawValue:
            ingestDeletion(event)
        default:
            return
        }
    }

    private func passToMesh(_ event: NostrEvent, geohash: String) {
        guard !isBeingViewed else {
            dependencies.rebroadcastToMesh(event, geohash)
            return
        }
        // The author picks the date and the length, so a post that the gateway would
        // not pass on must not take a place here.
        guard GatewayService.canRebroadcast(event, geohash: geohash, now: dependencies.now()) else { return }
        dropExpiredDeferredEvents()
        deferredRelayEvents.append((event, geohash))
        // Drop the oldest post, not the first to arrive: relays send stored posts
        // newest first.
        if deferredRelayEvents.count > Self.maxDeferredRelayEvents,
           let oldest = deferredRelayEvents.indices.min(by: {
               deferredRelayEvents[$0].event.created_at < deferredRelayEvents[$1].event.created_at
           }) {
            deferredRelayEvents.remove(at: oldest)
        }
    }

    /// A post can reach its NIP-40 expiration while it waits, and receivers drop it then.
    private func dropExpiredDeferredEvents() {
        let now = dependencies.now()
        deferredRelayEvents.removeAll { item in
            item.event.tags.contains { tag in
                tag.count >= 2 && tag[0].lowercased() == "expiration"
                    && NostrProtocol.parseExpirationDate(from: tag[1]).map { $0 <= now } == true
            }
        }
    }

    @discardableResult
    private func ingestTextNote(_ event: NostrEvent, validGeohashes: Set<String>) -> String? {
        let normalizedID = event.id.lowercased()
        let authorPubkey = event.pubkey.lowercased()
        guard !noteIDs.contains(normalizedID), !deletedEventIDs.contains(normalizedID) else { return nil }
        if pendingDeletionsByTargetID.value(for: normalizedID)?.contains(authorPubkey) == true {
            pendingDeletionsByTargetID.remove(normalizedID)
            recordDeletedEventID(normalizedID)
            return nil
        }

        // Single pass over tags: match any of our 9 cells + extract nick/expiration/teleport.
        // Note: `["t", "urgent"]` is ignored on untrusted public Nostr events so
        // arbitrary remote authors cannot pin spam to the top of Place/Home feeds.
        guard event.content.utf8.count <= String.maxFeedContentUTF8Bytes else { return nil }
        var matchedGeohash: String?
        var nick: String?
        var expiresAt: Date?
        var teleported = false
        for tag in event.tags where tag.count >= 2 {
            let key = tag[0].lowercased()
            switch key {
            case "g":
                if matchedGeohash == nil {
                    let candidate = tag[1].lowercased()
                    if validGeohashes.contains(candidate) {
                        matchedGeohash = candidate
                    }
                }
            case "n":
                if nick == nil {
                    nick = tag[1].normalizedNickname.truncatedToUTF8Bytes(String.maxNicknameUTF8Bytes).trimmedOrNilIfEmpty
                }
            case "expiration":
                if expiresAt == nil {
                    expiresAt = NostrProtocol.parseExpirationDate(from: tag[1])
                }
            case "t":
                let value = tag[1].lowercased()
                if value == "teleport" {
                    teleported = true
                }
            default:
                break
            }
        }
        guard let matchedGeohash else { return nil }
        // NIP-40: relays are not required to enforce expiration — drop
        // expired notes client-side so 24h dead drops actually vanish.
        let now = dependencies.now()
        if let expiresAt, expiresAt <= now { return nil }
        recordNoteID(normalizedID)

        // created_at is author-chosen; clamp so a future-dated note can't
        // hold the top of the newest-first list past the memory cap. The
        // bound is the board's clock-skew allowance: a bridged copy of an
        // accepted board post must keep its timestamp, or
        // UnifiedNotices.merge no longer recognizes it as the same notice.
        let latestAccepted = now
            .addingTimeInterval(TimeInterval(BoardStore.Limits.clockSkewMs) / 1000)
        let ts = min(Date(timeIntervalSince1970: TimeInterval(event.created_at)), latestAccepted)

        let threadRef = NostrProtocol.parseThreadReference(from: event.tags)
        let powDifficulty = NostrProtocol.validatedPoWDifficulty(idHex: event.id, tags: event.tags)
        let attachments = NostrProtocol.parseMediaAttachments(from: event.tags)

        let note = Note(
            id: normalizedID,
            pubkey: event.pubkey.lowercased(),
            content: event.content.clampedCombiningMarks,
            createdAt: ts,
            nickname: nick,
            geohash: matchedGeohash,
            expiresAt: expiresAt,
            isUrgent: false,
            rootEventID: threadRef?.rootEventID,
            replyToEventID: threadRef?.replyEventID,
            powDifficulty: powDifficulty,
            isTeleported: teleported,
            attachments: attachments
        )

        if let rootID = note.rootEventID {
            insertReplySorted(note, forRootID: rootID)
        } else {
            insertNoteSorted(note)
            enforceMemoryCap()
        }
        if note.expiresAt != nil {
            armExpiryPruneTimerIfNeeded()
        }
        if state != .ready {
            state = .ready
        }
        return matchedGeohash
    }

    @discardableResult
    private func ingestReaction(_ event: NostrEvent, validGeohashes: Set<String>) -> String? {
        let normalizedEventID = event.id.lowercased()
        let authorPubkey = event.pubkey.lowercased()
        guard !reactionEventIDs.contains(normalizedEventID),
              !deletedEventIDs.contains(normalizedEventID) else {
            return nil
        }
        if pendingDeletionsByTargetID.value(for: normalizedEventID)?.contains(authorPubkey) == true {
            pendingDeletionsByTargetID.remove(normalizedEventID)
            recordDeletedEventID(normalizedEventID)
            return nil
        }

        // Require the reaction to belong to one of our 9 subscribed cells.
        guard let matchedGeohash = event.tags.first(where: { tag in
            tag.count >= 2 && tag[0].lowercased() == "g" && validGeohashes.contains(tag[1].lowercased())
        })?[1].lowercased() else {
            return nil
        }

        guard let parsed = NostrProtocol.parseReactionTarget(from: event) else { return nil }
        recordReactionEventID(normalizedEventID)

        applyReaction(
            targetID: parsed.targetEventID,
            emoji: parsed.emoji,
            actorPubkey: authorPubkey,
            eventID: normalizedEventID
        )
        return matchedGeohash
    }

    /// Processes an inbound NIP-09 kind-5 deletion event. Verifies that the
    /// deletion author matches the original reaction or note author before
    /// retracting the reaction or removing the note. When the target event has
    /// not yet arrived (common during newest-first relay backfill), records a
    /// pending author-scoped deletion so the target is suppressed on arrival.
    private func ingestDeletion(_ event: NostrEvent) {
        let deleterPubkey = event.pubkey.lowercased()
        // Cap `e` tags processed per kind-5 event so a single crafted event
        // cannot flush `pendingDeletionsByTargetID` with thousands of bogus IDs.
        var processedTargets = 0
        for tag in event.tags where tag.count >= 2 && tag[0].lowercased() == "e" {
            guard processedTargets < 64 else { break }
            let targetID = tag[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard targetID.count == 64 else { continue }
            processedTargets += 1

            // 1. Retract a tracked kind-7 reaction if signed by the same author.
            if let meta = reactionMetaByEventID[targetID] {
                guard meta.actorPubkey == deleterPubkey else { continue }
                recordDeletedEventID(targetID)
                reactionMetaByEventID.removeValue(forKey: targetID)
                removeReaction(targetID: meta.targetID, emoji: meta.emoji, actorPubkey: meta.actorPubkey)
                let ownKey = Self.reactionTargetKey(targetID: meta.targetID, emoji: meta.emoji)
                if ownReactionEventIDs[ownKey] == targetID {
                    ownReactionEventIDs.removeValue(forKey: ownKey)
                }
                continue
            }

            // 2. Remove a top-level note or reply if signed by the same author.
            if let noteIndex = notes.firstIndex(where: { $0.id == targetID }) {
                guard notes[noteIndex].pubkey.lowercased() == deleterPubkey else { continue }
                recordDeletedEventID(targetID)
                let removed = notes.remove(at: noteIndex)
                liveRootNoteIDs.remove(removed.id)
                liveNoteIDs.remove(removed.id)
                continue
            }
            var matchedReply = false
            for (rootID, replies) in repliesByRootID {
                if let replyIndex = replies.firstIndex(where: { $0.id == targetID }) {
                    matchedReply = true
                    guard replies[replyIndex].pubkey.lowercased() == deleterPubkey else { break }
                    recordDeletedEventID(targetID)
                    var updated = replies
                    let removed = updated.remove(at: replyIndex)
                    liveNoteIDs.remove(removed.id)
                    if updated.isEmpty {
                        repliesByRootID.removeValue(forKey: rootID)
                    } else {
                        repliesByRootID[rootID] = updated
                    }
                    break
                }
            }
            if matchedReply {
                continue
            }

            // 3. Target has not arrived yet (e.g. descending relay backfill):
            // remember the deleter pubkey so a matching event is dropped on ingest.
            recordPendingDeletion(targetID: targetID, deleterPubkey: deleterPubkey)
        }
    }

    /// Immediately removes a locally known note/reply/reaction by event ID and
    /// suppresses future replay (used when deleting a bridged board post so its
    /// echoed kind-1 copy disappears in lockstep).
    func retractLocalEvent(id eventID: String) {
        let targetID = eventID.lowercased()
        recordDeletedEventID(targetID)
        if let meta = reactionMetaByEventID.removeValue(forKey: targetID) {
            removeReaction(targetID: meta.targetID, emoji: meta.emoji, actorPubkey: meta.actorPubkey)
            let ownKey = Self.reactionTargetKey(targetID: meta.targetID, emoji: meta.emoji)
            if ownReactionEventIDs[ownKey] == targetID {
                ownReactionEventIDs.removeValue(forKey: ownKey)
            }
            return
        }
        if notes.contains(where: { $0.id == targetID }) {
            notes.removeAll { $0.id == targetID }
            liveRootNoteIDs.remove(targetID)
            liveNoteIDs.remove(targetID)
            return
        }
        for (rootID, replies) in repliesByRootID {
            if replies.contains(where: { $0.id == targetID }) {
                let remaining = replies.filter { $0.id != targetID }
                liveNoteIDs.remove(targetID)
                if remaining.isEmpty {
                    repliesByRootID.removeValue(forKey: rootID)
                } else {
                    repliesByRootID[rootID] = remaining
                }
                return
            }
        }
    }

    func removeReaction(targetID: String, emoji: String, actorPubkey: String) {
        let normalizedTarget = targetID.lowercased()
        let normalizedActor = actorPubkey.lowercased()
        guard reactionActorsByTarget[normalizedTarget]?[emoji]?.remove(normalizedActor) != nil else {
            return
        }
        if reactionActorsByTarget[normalizedTarget]?[emoji]?.isEmpty == true {
            reactionActorsByTarget[normalizedTarget]?.removeValue(forKey: emoji)
            reactionEmojiOrderByTarget[normalizedTarget]?.removeAll { $0 == emoji }
        }
        if reactionActorsByTarget[normalizedTarget]?.isEmpty == true {
            reactionActorsByTarget.removeValue(forKey: normalizedTarget)
            reactionEmojiOrderByTarget.removeValue(forKey: normalizedTarget)
        }
        rebuildAggregatedReactions(forTargetID: normalizedTarget)
    }

    func isOwnPubkey(_ pubkeyHex: String) -> Bool {
        let lower = pubkeyHex.lowercased()
        if let ownPubkeyLower, lower == ownPubkeyLower { return true }
        if let ownPublicPubkeyLower, lower == ownPublicPubkeyLower { return true }
        return false
    }

    static let maxTrackedReplyThreads = 500
    static let maxTrackedReactionTargets = 1_000
    static let maxDistinctEmojisPerNote = 32
    static let maxActorsPerReaction = 500

    var nextReplyOrphanSweepAt = maxTrackedReplyThreads
    var nextReactionOrphanSweepAt = maxTrackedReactionTargets

    func applyReaction(targetID: String, emoji: String, actorPubkey: String, eventID: String) {
        let normalizedTarget = targetID.lowercased()
        let normalizedActor = actorPubkey.lowercased()
        let isOwn = isOwnPubkey(normalizedActor)
        // Cap orphan reaction maps so a relay flooding reactions to random
        // unknown event IDs cannot grow reaction dictionaries unboundedly.
        if reactionActorsByTarget[normalizedTarget] == nil,
           reactionActorsByTarget.count >= nextReactionOrphanSweepAt {
            let orphanKeys = reactionActorsByTarget.keys.filter { !liveNoteIDs.contains($0) }
            if orphanKeys.isEmpty {
                nextReactionOrphanSweepAt = reactionActorsByTarget.count + 250
            } else {
                for key in orphanKeys.prefix(max(1, reactionActorsByTarget.count / 4)) {
                    reactionActorsByTarget.removeValue(forKey: key)
                    reactionEmojiOrderByTarget.removeValue(forKey: key)
                    reactionsByNoteID.removeValue(forKey: key)
                }
                nextReactionOrphanSweepAt = max(Self.maxTrackedReactionTargets, reactionActorsByTarget.count)
            }
        }
        let existingByEmoji = reactionActorsByTarget[normalizedTarget]
        let existingActors = existingByEmoji?[emoji]
        let isNewEmoji = existingActors == nil
        if isNewEmoji, !isOwn, (existingByEmoji?.count ?? 0) >= Self.maxDistinctEmojisPerNote {
            return
        }
        if !isOwn,
           let existingActors,
           !existingActors.contains(normalizedActor),
           existingActors.count >= Self.maxActorsPerReaction {
            return
        }

        reactionMetaByEventID[eventID] = (targetID: normalizedTarget, emoji: emoji, actorPubkey: normalizedActor)
        let inserted = reactionActorsByTarget[normalizedTarget, default: [:]][emoji, default: []]
            .insert(normalizedActor).inserted

        if isOwn {
            ownReactionEventIDs[Self.reactionTargetKey(targetID: normalizedTarget, emoji: emoji)] = eventID
        }
        guard inserted else { return }
        if reactionEmojiOrderByTarget[normalizedTarget]?.contains(emoji) != true {
            reactionEmojiOrderByTarget[normalizedTarget, default: []].append(emoji)
        }
        rebuildAggregatedReactions(forTargetID: normalizedTarget)
    }

    private func rebuildAggregatedReactions(forTargetID targetID: String) {
        guard let byEmoji = reactionActorsByTarget[targetID], !byEmoji.isEmpty else {
            reactionsByNoteID.removeValue(forKey: targetID)
            return
        }
        let ownLower = ownPubkeyLower
        let ownPublicLower = ownPublicPubkeyLower
        let order = reactionEmojiOrderByTarget[targetID] ?? Array(byEmoji.keys)
        var aggregated: [AggregatedReaction] = []
        aggregated.reserveCapacity(order.count)
        for emoji in order {
            guard let actors = byEmoji[emoji], !actors.isEmpty else { continue }
            let includesMe = (ownLower.map { actors.contains($0) } ?? false)
                || (ownPublicLower.map { actors.contains($0) } ?? false)
            aggregated.append(AggregatedReaction(
                emoji: emoji,
                count: actors.count,
                includesCurrentUser: includesMe
            ))
        }
        if aggregated.isEmpty {
            reactionsByNoteID.removeValue(forKey: targetID)
        } else {
            reactionsByNoteID[targetID] = aggregated
        }
    }

    /// Inserts a top-level note in descending `createdAt` order via binary search.
    func insertNoteSorted(_ note: Note) {
        var low = 0
        var high = notes.count
        while low < high {
            let mid = (low + high) / 2
            if notes[mid].createdAt >= note.createdAt {
                low = mid + 1
            } else {
                high = mid
            }
        }
        notes.insert(note, at: low)
        liveRootNoteIDs.insert(note.id)
        liveNoteIDs.insert(note.id)
    }

    /// Inserts a NIP-10 reply in ascending `createdAt` order (oldest -> newest).
    func insertReplySorted(_ reply: Note, forRootID rootID: String) {
        // Cap total reply threads so replies targeting non-existent root IDs
        // cannot grow `repliesByRootID` without bound.
        if repliesByRootID[rootID] == nil,
           repliesByRootID.count >= nextReplyOrphanSweepAt {
            let orphanRoots = repliesByRootID.keys.filter { !liveRootNoteIDs.contains($0) }
            if orphanRoots.isEmpty {
                nextReplyOrphanSweepAt = repliesByRootID.count + 125
            } else {
                for orphan in orphanRoots.prefix(max(1, repliesByRootID.count / 4)) {
                    if let evicted = repliesByRootID.removeValue(forKey: orphan) {
                        for evictedReply in evicted {
                            liveNoteIDs.remove(evictedReply.id)
                        }
                    }
                }
                nextReplyOrphanSweepAt = max(Self.maxTrackedReplyThreads, repliesByRootID.count)
            }
        }
        var thread = repliesByRootID[rootID] ?? []
        var low = 0
        var high = thread.count
        while low < high {
            let mid = (low + high) / 2
            if thread[mid].createdAt <= reply.createdAt {
                low = mid + 1
            } else {
                high = mid
            }
        }
        thread.insert(reply, at: low)
        liveNoteIDs.insert(reply.id)
        if thread.count > maxRepliesPerThread {
            let overflow = thread.count - maxRepliesPerThread
            for evicted in thread.prefix(overflow) {
                liveNoteIDs.remove(evicted.id)
            }
            thread.removeFirst(overflow)
        }
        repliesByRootID[rootID] = thread
    }

    func recordNoteID(_ id: String) {
        noteIDs.insert(id)
        // Bound retired dedup history above the active root+reply population so
        // large active reply threads never trigger a permanent O(N) rebuild cliff.
        let pruneThreshold = max(maxNotesInMemory * 4, liveNoteIDs.count + maxNotesInMemory * 2)
        if noteIDs.count > pruneThreshold {
            // Keep all currently visible note & reply IDs so active items never duplicate.
            noteIDs = liveNoteIDs
            noteIDs.insert(id)
        }
    }

    func recordReactionEventID(_ id: String) {
        reactionEventIDs.insert(id)
        if reactionEventIDs.count > maxTrackedReactionEvents {
            let ownIDs = Set(ownReactionEventIDs.values)
            reactionEventIDs = ownIDs.union([id])
            reactionMetaByEventID = reactionMetaByEventID.filter { reactionEventIDs.contains($0.key) }
        }
    }

    func recordDeletedEventID(_ id: String) {
        deletedEventIDs.set(id, value: (), refreshOrder: false)
        deferredRelayEvents.removeAll { $0.event.id.lowercased() == id }
    }

    private func recordPendingDeletion(targetID: String, deleterPubkey: String) {
        var deleters = pendingDeletionsByTargetID.value(for: targetID) ?? []
        guard deleters.count < 8 || deleters.contains(deleterPubkey) else { return }
        deleters.insert(deleterPubkey)
        pendingDeletionsByTargetID.set(targetID, value: deleters, refreshOrder: false)
    }

    /// While `.connecting`, poll for a live target relay and re-subscribe as
    /// soon as one appears (fresh REQ, fresh EOSE tracking). The poll dies
    /// with the state: any subscribe/cancel invalidates it.
    private func scheduleConnectivityRetry(relays: [String]) {
        connectivityRetryTimer?.invalidate()
        let retryTimer = Timer.scheduledTimer(
            withTimeInterval: TransportConfig.uiGeoNotesConnectivityRetrySeconds,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.retryIfRelaysAvailable(relays: relays)
            }
        }
        retryTimer.tolerance = min(2.0, TransportConfig.uiGeoNotesConnectivityRetrySeconds * 0.25)
        connectivityRetryTimer = retryTimer
    }

    func retryIfRelaysAvailable(relays: [String]) {
        guard state == .connecting else {
            connectivityRetryTimer?.invalidate()
            connectivityRetryTimer = nil
            return
        }
        guard dependencies.anyRelayConnected(relays) else { return }
        connectivityRetryTimer?.invalidate()
        connectivityRetryTimer = nil
        SecureLogger.debug("LocationNotesManager: relay came up, retrying notes fetch for \(geohash)", category: .nostr)
        refresh()
    }

    /// Explicitly cancel the subscription. The prune timer stays alive (it
    /// holds only a weak self) so a reused instance — the notices sheet
    /// cancels on tab switch and refreshes on return — keeps pruning.
    func cancel() {
        if let sub = subscriptionID {
            dependencies.unsubscribe(sub)
            subscriptionID = nil
        }
        connectivityRetryTimer?.invalidate()
        connectivityRetryTimer = nil
        state = .idle
        errorMessage = nil
    }

    /// Panic-wipe hook: cancel relay subscriptions, stop timers, and erase
    /// in-memory notes, threads, reactions, and key state.
    func resetForPanic() {
        isSending = false
        cancel()
        expiryPruneTimer?.invalidate()
        expiryPruneTimer = nil
        directoryUpdateCancellable = nil
        networkAvailableCancellable = nil
        notes.removeAll(keepingCapacity: false)
        repliesByRootID.removeAll(keepingCapacity: false)
        reactionsByNoteID.removeAll(keepingCapacity: false)
        noteIDs.removeAll(keepingCapacity: false)
        liveRootNoteIDs.removeAll(keepingCapacity: false)
        liveNoteIDs.removeAll(keepingCapacity: false)
        nextReactionOrphanSweepAt = Self.maxTrackedReactionTargets
        nextReplyOrphanSweepAt = Self.maxTrackedReplyThreads
        reactionEventIDs.removeAll(keepingCapacity: false)
        reactionActorsByTarget.removeAll(keepingCapacity: false)
        reactionEmojiOrderByTarget.removeAll(keepingCapacity: false)
        ownReactionEventIDs.removeAll(keepingCapacity: false)
        reactionMetaByEventID.removeAll(keepingCapacity: false)
        deletedEventIDs.removeAll(keepingCapacity: false)
        pendingDeletionsByTargetID.removeAll(keepingCapacity: false)
        deferredRelayEvents.removeAll(keepingCapacity: false)
        ownPubkey = nil
        ownPublicPubkey = nil
        initialLoadComplete = false
    }
}
