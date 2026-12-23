//
// BoardStore.swift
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

/// Outcome of feeding a board packet into the store, so the transport can
/// decide whether the packet is still worth relaying.
enum BoardIngestResult {
    /// New post or tombstone accepted (or a quota rejected it locally while
    /// it remains valid for other devices).
    case accepted
    /// Already known; nothing changed.
    case duplicate
    /// Invalid, expired, or deleted; do not relay.
    case rejected
}

/// Persistent storage for bulletin-board posts and their tombstones.
///
/// Posts are signed public notices designed to outlive chat: they stay on
/// disk until their author-chosen expiry (max 7 days) and re-enter gossip
/// sync after a restart. Tombstones are retained until the deleted post's
/// original expiry so the delete keeps outrunning stale copies of the post.
///
/// The on-disk format is the raw signed packets themselves (like
/// `GossipMessageArchive`); state is rebuilt by re-verifying and re-ingesting
/// them on launch. Wiped on panic.
@Observable
final class BoardStore: @unchecked Sendable {
    enum Limits {
        static let maxPosts = 200
        static let maxPostsPerAuthor = 5
        /// Retention for a tombstone whose post we never saw: we cannot know
        /// the original expiry, so cap at the max post lifetime.
        static let orphanTombstoneLifetimeMs = BoardWireConstants.maxLifetimeMs
        /// Orphan tombstones name posts nobody here has seen, so their volume
        /// is entirely sender-controlled; cap them like posts.
        static let maxOrphanTombstones = 100
        static let maxOrphanTombstonesPerAuthor = 5
        /// Allowance for clock skew between peers when judging received
        /// timestamps against local time.
        static let clockSkewMs: UInt64 = 60 * 60 * 1000
        /// How far ahead of local time a post may be dated. Every way onto
        /// the mesh already refuses a carrying packet stamped further ahead
        /// than this, and a sender dates its post from the same clock, so
        /// no post from an honest clock falls outside it. A wider bound
        /// only lets a post claim to be newer than everything else.
        static let createdAtSkewMs: UInt64 = TransportConfig.bleMaxTimestampSkewMs
    }

    private struct StoredPost {
        let post: BoardPostPacket
        let packet: BitchatPacket
        let rawPacket: Data
        /// The post's place in the eviction order: its `createdAt`, but
        /// never later than the moment this device took the post in, so a
        /// post gains nothing by claiming to come from the future.
        let rankedAt: UInt64
    }

    private struct StoredTombstone {
        let tombstone: BoardTombstonePacket
        let packet: BitchatPacket
        let rawPacket: Data
        let retainUntil: UInt64
        /// True when no matching post was known at ingest time; only these
        /// count against the orphan caps.
        let isOrphan: Bool
    }

    /// On-disk entry: the raw signed packet, plus the retention deadline for
    /// tombstones (derived from the deleted post's original expiry, which is
    /// no longer recoverable once the post is gone), and the eviction rank for
    /// posts (it depends on when the post arrived). Older files have no rank.
    private struct PersistedEntry: Codable {
        let packet: Data
        let retainUntil: UInt64?
        let rankedAt: UInt64?
    }

    static let shared = BoardStore()

    /// Live posts, updated on the main thread for the board UI.
    private(set) var postsSnapshot: [BoardPostPacket] = []

    /// Fires on the main thread for each post newly accepted from the wire
    /// (radio, sync, or local echo) — not for disk restores. Drives the
    /// local new-pin chat alerts; duplicates never fire twice because the
    /// store rejects them.
    @ObservationIgnored let postArrivals = PassthroughSubject<BoardPostPacket, Never>()

    /// Fires on the main thread after a panic wipe so derived state (pending
    /// alerts, unseen badges) is dropped along with the posts themselves.
    @ObservationIgnored let didWipe = PassthroughSubject<Void, Never>()

    @ObservationIgnored private var posts: [StoredPost] = []
    @ObservationIgnored private var tombstones: [StoredTombstone] = []
    /// Signing keys of the authors this device has its own reason to trust,
    /// as the transport last gave them. Read only when the board is full.
    @ObservationIgnored private var trustedAuthorKeys: Set<Data> = []
    @ObservationIgnored private let queue = DispatchQueue(label: "chat.bitchat.board.store")
    @ObservationIgnored private let fileStore: AppSupportFileStore
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let readData: (URL) throws -> Data
    @ObservationIgnored private let notificationCenter: NotificationCenter
    @ObservationIgnored private var protectedDataObserver: NSObjectProtocol?
    /// A protected file can be present but unreadable during an iOS background
    /// wake before first unlock. Keep that distinct from an absent file so
    /// in-memory mutations never overwrite the unread durable snapshot.
    @ObservationIgnored private var diskLoadDeferred = false
    @ObservationIgnored private var needsPersistAfterDeferredLoad = false

    /// - Parameter fileURL: Overrides the on-disk location (tests). Ignored
    ///   when `persistsToDisk` is false.
    init(
        persistsToDisk: Bool = true,
        fileURL: URL? = nil,
        now: @escaping () -> Date = Date.init,
        readData: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) },
        notificationCenter: NotificationCenter = .default
    ) {
        self.now = now
        self.readData = readData
        self.notificationCenter = notificationCenter
        self.fileStore = AppSupportFileStore(
            persistsToDisk: persistsToDisk,
            fileURL: fileURL,
            subdirectory: "board",
            fileName: "posts.json",
            protection: .untilFirstUserAuthentication
        )
        if self.fileStore.fileURL != nil {
            protectedDataObserver = notificationCenter.addObserver(
                forName: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.queue.async { [weak self] in
                    self?.handleProtectedDataAvailableLocked()
                }
            }
            // Restore off the calling thread (cold launch on MainActor) on the
            // serial store queue. Every synchronous accessor (`posts`,
            // `syncCandidates`, `ingest`, `wipe`) serializes on `queue` after
            // restore without blocking `init()`, while `postsSnapshot`
            // updates asynchronously once restore completes.
            queue.async { [self] in
                loadFromDiskLocked()
            }
        }
    }

    deinit {
        if let protectedDataObserver {
            notificationCenter.removeObserver(protectedDataObserver)
        }
    }

    // MARK: - Ingest

    /// Ingest a board packet whose payload decodes to `wire`. The caller must
    /// have verified the wire signature already (`BoardWire.verifySignature`).
    @discardableResult
    func ingest(_ wire: BoardWire, packet: BitchatPacket) -> BoardIngestResult {
        guard let rawPacket = packet.toBinaryData(padding: false) else { return .rejected }
        let nowMs = currentMs()
        return queue.sync {
            let postIDsBefore = posts.map(\.post.postID)
            let result = ingestLocked(wire, packet: packet, rawPacket: rawPacket, nowMs: nowMs)
            if posts.map(\.post.postID) != postIDsBefore {
                publishSnapshotLocked()
            }
            if result == .accepted {
                persistLocked()
                if case .post(let post) = wire,
                   posts.contains(where: { $0.post.postID == post.postID }) {
                    DispatchQueue.main.async { [weak self] in
                        self?.postArrivals.send(post)
                    }
                }
            }
            return result
        }
    }

    /// Ingest for the transport, which also names the authors this device
    /// has its own reason to trust, by signing key. When the board is full
    /// their posts are the last to go. The store keeps the latest set it
    /// was given.
    @discardableResult
    func ingest(_ wire: BoardWire, packet: BitchatPacket, trustedAuthors: Set<Data>) -> BoardIngestResult {
        queue.sync { trustedAuthorKeys = trustedAuthors }
        return ingest(wire, packet: packet)
    }

    // MARK: - Reads

    /// Live posts scoped to one board (geohash, or "" for the mesh board).
    func posts(forGeohash geohash: String) -> [BoardPostPacket] {
        let nowMs = currentMs()
        return queue.sync {
            if diskLoadDeferred {
                _ = resolveDeferredLoadLocked()
            }
            let countBefore = posts.count
            pruneExpiredLocked(nowMs: nowMs)
            if posts.count != countBefore {
                publishSnapshotLocked()
            }
            return posts.map(\.post).filter { $0.geohash == geohash }
        }
    }

    /// Raw signed packets (posts and live tombstones) for gossip sync rounds.
    func syncCandidates() -> [BitchatPacket] {
        let nowMs = currentMs()
        return queue.sync {
            if diskLoadDeferred {
                _ = resolveDeferredLoadLocked()
            }
            let countBefore = posts.count
            pruneExpiredLocked(nowMs: nowMs)
            if posts.count != countBefore {
                publishSnapshotLocked()
            }
            return posts.map(\.packet) + tombstones.map(\.packet)
        }
    }

    // MARK: - Maintenance

    /// Drops expired posts and tombstones, updating `postsSnapshot` and disk
    /// storage if anything changed.
    func pruneExpired() {
        let nowMs = currentMs()
        queue.sync {
            if diskLoadDeferred {
                _ = resolveDeferredLoadLocked()
            }
            let postsBefore = posts.count
            let tombstonesBefore = tombstones.count
            pruneExpiredLocked(nowMs: nowMs)
            if posts.count != postsBefore {
                publishSnapshotLocked()
            }
            if posts.count != postsBefore || tombstones.count != tombstonesBefore {
                persistLocked()
            }
        }
    }

    /// Panic wipe: drop all board data from memory and disk, returning `true`
    /// only when any persisted file is confirmed absent.
    @discardableResult
    func wipe() -> Bool {
        queue.sync {
            diskLoadDeferred = false
            needsPersistAfterDeferredLoad = false
            posts.removeAll()
            tombstones.removeAll()
            trustedAuthorKeys.removeAll()
            let removed = fileStore.removeVerifyingAbsence()
            publishSnapshotLocked()
            DispatchQueue.main.async { [weak self] in
                self?.didWipe.send()
            }
            return removed
        }
    }

    // MARK: - Internals (call only on `queue`)

    private func ingestLocked(
        _ wire: BoardWire,
        packet: BitchatPacket,
        rawPacket: Data,
        nowMs: UInt64,
        retainUntilOverride: UInt64? = nil,
        storedRank: UInt64? = nil
    ) -> BoardIngestResult {
        pruneExpiredLocked(nowMs: nowMs)
        switch wire {
        case .post(let post):
            return ingestPostLocked(
                post,
                packet: packet,
                rawPacket: rawPacket,
                nowMs: nowMs,
                storedRank: storedRank
            )
        case .tombstone(let tombstone):
            return ingestTombstoneLocked(
                tombstone,
                packet: packet,
                rawPacket: rawPacket,
                nowMs: nowMs,
                retainUntilOverride: retainUntilOverride
            )
        }
    }

    private func ingestPostLocked(
        _ post: BoardPostPacket,
        packet: BitchatPacket,
        rawPacket: Data,
        nowMs: UInt64,
        storedRank: UInt64?
    ) -> BoardIngestResult {
        guard post.expiresAt > nowMs else { return .rejected }
        // Receive-time sanity (this is the single chokepoint for radio, sync,
        // and disk restores): the decoder only enforces the createdAt to
        // expiresAt span, so a forged future createdAt would sort ahead of
        // honest posts and hold a store slot without ever pruning.
        guard post.createdAt <= nowMs &+ Limits.createdAtSkewMs,
              post.expiresAt <= nowMs &+ BoardWireConstants.maxLifetimeMs &+ Limits.clockSkewMs else {
            return .rejected
        }
        if tombstones.contains(where: { $0.tombstone.postID == post.postID && $0.tombstone.authorSigningKey == post.authorSigningKey }) {
            return .rejected
        }
        guard !posts.contains(where: { $0.post.postID == post.postID }) else { return .duplicate }

        // A rank from disk can only lower the rank, so a restart or a changed
        // file never moves a post up.
        posts.append(StoredPost(
            post: post,
            packet: packet,
            rawPacket: rawPacket,
            rankedAt: min(post.createdAt, nowMs, storedRank ?? .max)
        ))

        // Per-author cap, then global cap; the lowest-ranked posts go first.
        let authorPosts = posts.filter { $0.post.authorSigningKey == post.authorSigningKey }
        if authorPosts.count > Limits.maxPostsPerAuthor {
            evictLowestRankedLocked(from: authorPosts, keep: Limits.maxPostsPerAuthor)
        }
        if posts.count > Limits.maxPosts {
            // Signing keys cost nothing to make, so the per-author cap does
            // not stop one sender from filling the board under many keys.
            // Posts by authors this device trusts go only when no other
            // post is left to drop.
            let excess = posts.count - Limits.maxPosts
            let others = posts.filter { !trustedAuthorKeys.contains($0.post.authorSigningKey) }
            evictLowestRankedLocked(from: others, keep: max(0, others.count - excess))
            if posts.count > Limits.maxPosts {
                evictLowestRankedLocked(from: posts, keep: Limits.maxPosts)
            }
        }
        // Even when the new post itself was the eviction victim it stays
        // valid mesh-wide; peers with room should still receive it.
        return .accepted
    }

    private func ingestTombstoneLocked(
        _ tombstone: BoardTombstonePacket,
        packet: BitchatPacket,
        rawPacket: Data,
        nowMs: UInt64,
        retainUntilOverride: UInt64? = nil
    ) -> BoardIngestResult {
        // Dedup by (postID, authorSigningKey) so an attacker's orphan tombstone
        // signed with a different key cannot block the genuine author's
        // tombstone from deleting their post.
        guard !tombstones.contains(where: {
            $0.tombstone.postID == tombstone.postID
                && $0.tombstone.authorSigningKey == tombstone.authorSigningKey
        }) else { return .duplicate }

        // Cap retention by both the claimed deletion time (so a doctored file
        // cannot pin a tombstone past any legal expiry) and the receive time:
        // deletedAt is sender-chosen, so a far-future value must not retain
        // the tombstone longer than any post still able to arrive could live.
        let (deletedPlusLifetime, deletedOverflow) = tombstone.deletedAt
            .addingReportingOverflow(Limits.orphanTombstoneLifetimeMs)
        let claimedRetain = deletedOverflow ? UInt64.max : deletedPlusLifetime
        let maxRetain = min(
            claimedRetain,
            nowMs &+ Limits.orphanTombstoneLifetimeMs &+ Limits.clockSkewMs
        )
        let retainUntil: UInt64
        let isOrphan: Bool
        if let index = posts.firstIndex(where: { $0.post.postID == tombstone.postID }) {
            let target = posts[index].post
            // Only the author's key can delete: the tombstone signature was
            // already verified against its embedded key, so it suffices to
            // require that key to be the post's author key.
            guard target.authorSigningKey == tombstone.authorSigningKey else { return .rejected }
            retainUntil = target.expiresAt
            isOrphan = false
            posts.remove(at: index)
            tombstones.removeAll {
                $0.tombstone.postID == tombstone.postID
                    && $0.tombstone.authorSigningKey != tombstone.authorSigningKey
            }
        } else if let retainUntilOverride {
            // Restored from disk: the post is long gone, so trust the
            // retention deadline recorded when the delete was first applied.
            // Orphans were already capped when first ingested off the air.
            retainUntil = min(retainUntilOverride, maxRetain)
            isOrphan = false
        } else {
            // Post unknown (tombstone raced ahead); keep it around so the
            // post is suppressed if it arrives later.
            retainUntil = maxRetain
            isOrphan = true
        }
        guard retainUntil > nowMs else { return .rejected }
        tombstones.append(StoredTombstone(tombstone: tombstone, packet: packet, rawPacket: rawPacket, retainUntil: retainUntil, isOrphan: isOrphan))
        if isOrphan {
            enforceOrphanTombstoneCapsLocked(author: tombstone.authorSigningKey)
        }
        // Like posts, a locally evicted tombstone stays valid mesh-wide.
        return .accepted
    }

    /// Orphan tombstones reference posts we never saw, so a peer can mint
    /// unlimited valid ones for random IDs; bound them per author and
    /// globally, evicting the oldest received first (array order).
    private func enforceOrphanTombstoneCapsLocked(author: Data) {
        let authorOrphans = tombstones.filter { $0.isOrphan && $0.tombstone.authorSigningKey == author }
        if authorOrphans.count > Limits.maxOrphanTombstonesPerAuthor {
            removeTombstonesLocked(authorOrphans.prefix(authorOrphans.count - Limits.maxOrphanTombstonesPerAuthor))
        }
        let orphans = tombstones.filter(\.isOrphan)
        if orphans.count > Limits.maxOrphanTombstones {
            removeTombstonesLocked(orphans.prefix(orphans.count - Limits.maxOrphanTombstones))
        }
    }

    private func removeTombstonesLocked(_ victims: ArraySlice<StoredTombstone>) {
        guard !victims.isEmpty else { return }
        let victimKeys = Set(victims.map { $0.tombstone.postID + $0.tombstone.authorSigningKey })
        tombstones.removeAll {
            $0.isOrphan && victimKeys.contains($0.tombstone.postID + $0.tombstone.authorSigningKey)
        }
    }

    /// Drops all but `keep` of `candidates`, lowest rank first; among equal
    /// ranks the post received earlier goes first. `candidates` must be in
    /// `posts` order, which is the order of arrival.
    private func evictLowestRankedLocked(from candidates: [StoredPost], keep: Int) {
        let victims = candidates.enumerated()
            .sorted { ($0.element.rankedAt, $0.offset) < ($1.element.rankedAt, $1.offset) }
            .prefix(max(0, candidates.count - keep))
        guard !victims.isEmpty else { return }
        let victimIDs = Set(victims.map { $0.element.post.postID })
        posts.removeAll { victimIDs.contains($0.post.postID) }
    }

    private func pruneExpiredLocked(nowMs: UInt64) {
        posts.removeAll { $0.post.expiresAt <= nowMs }
        tombstones.removeAll { $0.retainUntil <= nowMs }
    }

    private func publishSnapshotLocked() {
        let snapshot = posts.map(\.post)
        DispatchQueue.main.async { [weak self] in
            self?.postsSnapshot = snapshot
        }
    }

    private func currentMs() -> UInt64 {
        UInt64(max(0, now().timeIntervalSince1970) * 1000)
    }

    // MARK: - Persistence

    private func persistLocked() {
        if diskLoadDeferred && !resolveDeferredLoadLocked() {
            needsPersistAfterDeferredLoad = true
            return
        }
        needsPersistAfterDeferredLoad = false
        let payloads = posts.map { PersistedEntry(packet: $0.rawPacket, retainUntil: nil, rankedAt: $0.rankedAt) }
            + tombstones.map { PersistedEntry(packet: $0.rawPacket, retainUntil: $0.retainUntil, rankedAt: nil) }
        do {
            try fileStore.saveJSON(payloads, isEmpty: payloads.isEmpty)
        } catch {
            SecureLogger.error("Failed to persist board store: \(error)", category: .session)
        }
    }

    private func handleProtectedDataAvailableLocked() {
        guard diskLoadDeferred else { return }
        if resolveDeferredLoadLocked() && needsPersistAfterDeferredLoad {
            persistLocked()
        }
    }

    private func loadFromDiskLocked() {
        _ = attemptDiskMergeLocked()
    }

    @discardableResult
    private func resolveDeferredLoadLocked() -> Bool {
        guard diskLoadDeferred else { return true }
        return attemptDiskMergeLocked()
    }

    @discardableResult
    private func attemptDiskMergeLocked() -> Bool {
        guard fileStore.fileURL != nil else {
            diskLoadDeferred = false
            return true
        }
        do {
            guard let payloads = try fileStore.loadJSON([PersistedEntry].self, readData: readData) else {
                diskLoadDeferred = false
                return true
            }
            let nowMs = currentMs()
            for entry in payloads {
                guard let packet = BitchatPacket.from(entry.packet),
                      packet.type == MessageType.boardPost.rawValue,
                      let wire = BoardWire.decode(from: packet.payload),
                      wire.verifySignature() else { continue }
                _ = ingestLocked(
                    wire,
                    packet: packet,
                    rawPacket: entry.packet,
                    nowMs: nowMs,
                    retainUntilOverride: entry.retainUntil,
                    storedRank: entry.rankedAt
                )
            }
            diskLoadDeferred = false
            publishSnapshotLocked()
            fileStore.migrateProtectionIfNeeded(logContext: "board store")
            return true
        } catch let error as DecodingError {
            diskLoadDeferred = false
            SecureLogger.error("Failed to decode board store: \(error)", category: .session)
            return true
        } catch {
            diskLoadDeferred = true
            SecureLogger.warning("Board store unavailable; deferring load until protected data is available: \(error)", category: .session)
            return false
        }
    }
}
