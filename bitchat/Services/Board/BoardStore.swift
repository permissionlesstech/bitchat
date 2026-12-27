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
/// sync after a restart.
///
/// Tombstones are retained up to the deleted post's original expiry,
/// or at most the max post lifetime plus clock skew for orphans.
/// Matched and orphan pools have separate per-author and global caps.
/// Each pool evicts its oldest entry first, with promoted orphans
/// joining the matched pool as its newest entry.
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
        /// Matched tombstones correspond to posts previously seen and deleted,
        /// kept in a separate pool so orphan floods cannot evict real deletes.
        static let maxMatchedTombstones = 200
        static let maxMatchedTombstonesPerAuthor = 25
        /// Allowance for clock skew between peers when judging received
        /// timestamps against local time.
        static let clockSkewMs: UInt64 = 60 * 60 * 1000
    }

    private struct StoredPost {
        let post: BoardPostPacket
        let packet: BitchatPacket
        let rawPacket: Data
    }

    private struct StoredTombstone {
        let tombstone: BoardTombstonePacket
        let packet: BitchatPacket
        let rawPacket: Data
        let retainUntil: UInt64
        /// True when no matching post was known at ingest time; orphan and
        /// matched tombstones are capped in separate pools.
        let isOrphan: Bool
    }

    /// On-disk entry: the raw signed packet, plus the retention deadline and
    /// pool flag for tombstones (derived from the deleted post's original
    /// expiry, which is no longer recoverable once the post is gone).
    private struct PersistedEntry: Codable {
        let packet: Data
        let retainUntil: UInt64?
        let isOrphan: Bool?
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
            if diskLoadDeferred {
                _ = resolveDeferredLoadLocked()
            }
            let postIDsBefore = posts.map(\.post.postID)
            let orphansBefore = orphanCountLocked()
            let result = ingestLocked(wire, packet: packet, rawPacket: rawPacket, nowMs: nowMs)
            if posts.map(\.post.postID) != postIDsBefore {
                publishSnapshotLocked()
            }
            if result == .accepted || orphanCountLocked() != orphansBefore {
                persistLocked()
            }
            if result == .accepted,
               case .post(let post) = wire,
               posts.contains(where: { $0.post.postID == post.postID }) {
                DispatchQueue.main.async { [weak self] in
                    self?.postArrivals.send(post)
                }
            }
            return result
        }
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
        isOrphanOverride: Bool? = nil
    ) -> BoardIngestResult {
        pruneExpiredLocked(nowMs: nowMs)
        switch wire {
        case .post(let post):
            return ingestPostLocked(
                post,
                packet: packet,
                rawPacket: rawPacket,
                nowMs: nowMs
            )
        case .tombstone(let tombstone):
            return ingestTombstoneLocked(
                tombstone,
                packet: packet,
                rawPacket: rawPacket,
                nowMs: nowMs,
                retainUntilOverride: retainUntilOverride,
                isOrphanOverride: isOrphanOverride
            )
        }
    }

    private func ingestPostLocked(
        _ post: BoardPostPacket,
        packet: BitchatPacket,
        rawPacket: Data,
        nowMs: UInt64
    ) -> BoardIngestResult {
        guard post.expiresAt > nowMs else { return .rejected }
        // Receive-time sanity (this is the single chokepoint for radio, sync,
        // and disk restores): the decoder only enforces the createdAt to
        // expiresAt span, so a forged future createdAt would sort ahead of
        // honest posts and hold a store slot without ever pruning.
        guard post.createdAt <= nowMs &+ Limits.clockSkewMs,
              post.expiresAt <= nowMs &+ BoardWireConstants.maxLifetimeMs &+ Limits.clockSkewMs else {
            return .rejected
        }
        if let index = tombstones.firstIndex(where: { $0.tombstone.postID == post.postID && $0.tombstone.authorSigningKey == post.authorSigningKey }) {
            // Receiving the genuine signed post proves the tombstone matched a
            // real post, so promote it out of the orphan pool and tighten retention.
            if tombstones[index].isOrphan {
                promoteOrphanTombstoneLocked(at: index, retainUntilLimit: post.expiresAt)
            }
            return .rejected
        }
        guard !posts.contains(where: { $0.post.postID == post.postID }) else { return .duplicate }

        posts.append(StoredPost(post: post, packet: packet, rawPacket: rawPacket))

        // Per-author cap, then global cap; oldest posts are evicted first.
        let authorPosts = posts.filter { $0.post.authorSigningKey == post.authorSigningKey }
        if authorPosts.count > Limits.maxPostsPerAuthor {
            evictOldestLocked(from: authorPosts, keep: Limits.maxPostsPerAuthor)
        }
        if posts.count > Limits.maxPosts {
            evictOldestLocked(from: posts, keep: Limits.maxPosts)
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
        retainUntilOverride: UInt64? = nil,
        isOrphanOverride: Bool? = nil
    ) -> BoardIngestResult {
        // Dedup by (postID, authorSigningKey) so an attacker's orphan tombstone
        // signed with a different key cannot block the genuine author's
        // tombstone from deleting their post.
        if let existingIndex = tombstones.firstIndex(where: {
            $0.tombstone.postID == tombstone.postID
                && $0.tombstone.authorSigningKey == tombstone.authorSigningKey
        }) {
            if tombstones[existingIndex].isOrphan,
               isOrphanOverride == false,
               let retainUntilOverride {
                promoteOrphanTombstoneLocked(at: existingIndex, retainUntilLimit: retainUntilOverride)
            }
            return .duplicate
        }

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
            // Preserve the persisted orphan flag; legacy entries without one
            // default to matched so upgrades do not evict prior real deletes,
            // while still enforcing the matched-tombstone caps.
            retainUntil = min(retainUntilOverride, maxRetain)
            isOrphan = isOrphanOverride ?? false
        } else {
            // Post unknown (tombstone raced ahead); keep it around so the
            // post is suppressed if it arrives later.
            retainUntil = maxRetain
            isOrphan = true
        }
        guard retainUntil > nowMs else { return .rejected }
        tombstones.append(StoredTombstone(tombstone: tombstone, packet: packet, rawPacket: rawPacket, retainUntil: retainUntil, isOrphan: isOrphan))
        enforceTombstoneCapsLocked(author: tombstone.authorSigningKey, isOrphan: isOrphan)
        // Like posts, a locally evicted tombstone stays valid mesh-wide.
        return .accepted
    }

    private func orphanCountLocked() -> Int {
        tombstones.reduce(0) { $0 + ($1.isOrphan ? 1 : 0) }
    }

    private func promoteOrphanTombstoneLocked(at index: Int, retainUntilLimit: UInt64) {
        let existing = tombstones.remove(at: index)
        tombstones.append(StoredTombstone(
            tombstone: existing.tombstone,
            packet: existing.packet,
            rawPacket: existing.rawPacket,
            retainUntil: min(existing.retainUntil, retainUntilLimit),
            isOrphan: false
        ))
        enforceTombstoneCapsLocked(author: existing.tombstone.authorSigningKey, isOrphan: false)
    }

    /// Bounds tombstones per author and globally within their own pool
    /// (orphan vs matched) so a flood in one pool cannot evict entries from
    /// the other. Evicts the oldest entry in each pool first (array order).
    private func enforceTombstoneCapsLocked(author: Data, isOrphan: Bool) {
        let perAuthorCap = isOrphan ? Limits.maxOrphanTombstonesPerAuthor : Limits.maxMatchedTombstonesPerAuthor
        let globalCap = isOrphan ? Limits.maxOrphanTombstones : Limits.maxMatchedTombstones
        let authorPool = tombstones.filter { $0.isOrphan == isOrphan && $0.tombstone.authorSigningKey == author }
        if authorPool.count > perAuthorCap {
            removeTombstonesLocked(authorPool.prefix(authorPool.count - perAuthorCap), isOrphan: isOrphan)
        }
        let pool = tombstones.filter { $0.isOrphan == isOrphan }
        if pool.count > globalCap {
            removeTombstonesLocked(pool.prefix(pool.count - globalCap), isOrphan: isOrphan)
        }
    }

    private func removeTombstonesLocked(_ victims: ArraySlice<StoredTombstone>, isOrphan: Bool) {
        guard !victims.isEmpty else { return }
        let victimKeys = Set(victims.map { $0.tombstone.postID + $0.tombstone.authorSigningKey })
        tombstones.removeAll {
            $0.isOrphan == isOrphan
                && victimKeys.contains($0.tombstone.postID + $0.tombstone.authorSigningKey)
        }
    }

    private func evictOldestLocked(from candidates: [StoredPost], keep: Int) {
        let victims = candidates
            .sorted { $0.post.createdAt < $1.post.createdAt }
            .prefix(max(0, candidates.count - keep))
        guard !victims.isEmpty else { return }
        let victimIDs = Set(victims.map { $0.post.postID })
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
        let payloads = posts.map { PersistedEntry(packet: $0.rawPacket, retainUntil: nil, isOrphan: nil) }
            + tombstones.map { PersistedEntry(packet: $0.rawPacket, retainUntil: $0.retainUntil, isOrphan: $0.isOrphan) }
        do {
            try fileStore.saveJSON(payloads, isEmpty: payloads.isEmpty)
        } catch {
            SecureLogger.error("Failed to persist board store: \(error)", category: .session)
        }
    }

    private func handleProtectedDataAvailableLocked() {
        _ = resolveDeferredLoadLocked()
    }

    private func loadFromDiskLocked() {
        _ = attemptDiskMergeLocked()
    }

    @discardableResult
    private func resolveDeferredLoadLocked() -> Bool {
        guard diskLoadDeferred else { return true }
        let resolved = attemptDiskMergeLocked()
        if resolved && needsPersistAfterDeferredLoad {
            persistLocked()
        }
        return resolved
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
            // Replay older durable entries before entries received while locked
            // so eviction, retention, and pool promotion hold.
            let nowMs = currentMs()
            pruneExpiredLocked(nowMs: nowMs)
            let deferredTombstones = tombstones
            let deferredPosts = posts
            posts.removeAll()
            tombstones.removeAll()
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
                    isOrphanOverride: entry.isOrphan
                )
            }
            let diskEntriesTrimmed = posts.count + tombstones.count < payloads.count
            for item in deferredTombstones {
                _ = ingestLocked(
                    .tombstone(item.tombstone),
                    packet: item.packet,
                    rawPacket: item.rawPacket,
                    nowMs: nowMs,
                    retainUntilOverride: item.retainUntil,
                    isOrphanOverride: item.isOrphan
                )
            }
            for item in deferredPosts {
                _ = ingestLocked(
                    .post(item.post),
                    packet: item.packet,
                    rawPacket: item.rawPacket,
                    nowMs: nowMs
                )
            }
            diskLoadDeferred = false
            publishSnapshotLocked()
            if diskEntriesTrimmed {
                persistLocked()
            } else {
                fileStore.migrateProtectionIfNeeded(logContext: "board store")
            }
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
