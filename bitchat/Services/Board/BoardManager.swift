//
// BoardManager.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitLogger
import Combine
import Foundation
import Observation

/// UI-facing coordinator for the bulletin board: builds and signs posts and
/// tombstones with the device's Noise signing key, hands them to the mesh
/// transport, and mirrors the store's live posts for SwiftUI.
@Observable
@MainActor
final class BoardManager {
    /// Live posts across all boards, newest state from the store.
    private(set) var posts: [BoardPostPacket] = []

    @ObservationIgnored private let transport: Transport
    @ObservationIgnored private let store: BoardStore
    @ObservationIgnored private let now: () -> Date
    /// Board broadcast rides the mesh only; absent on other transports.
    private var boardTransport: MeshBoardBroadcasting? { transport as? MeshBoardBroadcasting }
    /// Publishes a bridged kind-1 note (expiring with the board post via
    /// NIP-40) and returns its Nostr event id, or nil when bridging failed or
    /// was skipped.
    @ObservationIgnored private let publishToNostr: (_ content: String, _ geohash: String, _ nickname: String, _ expiresAtMs: UInt64, _ urgent: Bool) -> String?
    /// Requests NIP-09 deletion of a previously bridged note.
    @ObservationIgnored private let deleteFromNostr: (_ eventID: String, _ geohash: String) -> Void
    /// Bridged Nostr event ids by postID, for merged deletes. In-memory only:
    /// after a relaunch `deletePost` looks for the Nostr copy among the
    /// loaded notes instead.
    @ObservationIgnored private var bridgedEventIDs: [Data: String] = [:]
    @ObservationIgnored private var postsObservation: ObservationToken?
    @ObservationIgnored private var wipeCancellable: AnyCancellable?

    init(
        transport: Transport,
        store: BoardStore = .shared,
        now: @escaping () -> Date = Date.init,
        publishToNostr: ((String, String, String, UInt64, Bool) -> String?)? = nil,
        deleteFromNostr: ((String, String) -> Void)? = nil
    ) {
        self.transport = transport
        self.store = store
        self.now = now
        self.publishToNostr = publishToNostr ?? Self.livePublishToNostr
        self.deleteFromNostr = deleteFromNostr ?? Self.liveDeleteFromNostr
        self.posts = store.postsSnapshot
        postsObservation = ObservationToken.observe({ [weak store] in
            store?.postsSnapshot ?? []
        }) { [weak self] snapshot in
            self?.posts = snapshot
        }
        wipeCancellable = store.didWipe
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                self?.bridgedEventIDs.removeAll(keepingCapacity: false)
            }
    }

    /// Triggers an expiry sweep in the underlying store so `posts` stays fresh
    /// even when no new wire packets or gossip sync rounds have arrived.
    func pruneExpired() {
        store.pruneExpired()
    }

    /// Posts for one board context, unexpired only, urgent first, then newest first.
    func posts(forGeohash geohash: String) -> [BoardPostPacket] {
        let normalizedGeohash = geohash.lowercased()
        let nowMs = UInt64(max(0, now().timeIntervalSince1970) * 1000)
        return posts
            .filter { $0.geohash == normalizedGeohash && $0.expiresAt > nowMs }
            .sorted {
                if $0.isUrgent != $1.isUrgent { return $0.isUrgent }
                return $0.createdAt > $1.createdAt
            }
    }

    func isOwnPost(_ post: BoardPostPacket) -> Bool {
        let key = transport.noiseSigningPublicKeyData()
        return !key.isEmpty && key == post.authorSigningKey
    }

    /// Creates, signs, and broadcasts a board post. Returns false when the
    /// content is empty/oversized or signing fails.
    @discardableResult
    func createPost(
        content: String,
        geohash: String,
        urgent: Bool,
        lifetime: TimeInterval,
        nickname: String
    ) -> Bool {
        guard let trimmed = content.trimmedOrNilIfEmpty,
              trimmed.utf8.count <= BoardWireConstants.contentMaxBytes else {
            return false
        }
        let normalizedGeohash = geohash.lowercased()
        guard normalizedGeohash.isEmpty || (
            normalizedGeohash.count <= BoardWireConstants.geohashMaxLength
                && Geohash.isValidGeohash(normalizedGeohash)
        ) else {
            return false
        }
        let signingKey = transport.noiseSigningPublicKeyData()
        guard signingKey.count == BoardWireConstants.signingKeyLength else { return false }

        var cleanNickname = nickname
        while cleanNickname.utf8.count > BoardWireConstants.nicknameMaxBytes {
            cleanNickname.removeLast()
        }
        let createdAt = UInt64(max(0, now().timeIntervalSince1970) * 1000)
        let maxLifetimeSeconds = TimeInterval(BoardWireConstants.maxLifetimeMs) / 1000
        let safeLifetimeSeconds = lifetime.isFinite
            ? max(1, min(lifetime, maxLifetimeSeconds))
            : maxLifetimeSeconds
        let lifetimeMs = min(
            UInt64((safeLifetimeSeconds * 1000).rounded()),
            BoardWireConstants.maxLifetimeMs
        )
        let expiresAt = createdAt + lifetimeMs
        let flags: UInt8 = urgent ? BoardPostPacket.urgentFlag : 0
        var postID = Data(count: BoardWireConstants.postIDLength)
        let status = postID.withUnsafeMutableBytes { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return SecRandomCopyBytes(kSecRandomDefault, buffer.count, base)
        }
        guard status == errSecSuccess else { return false }

        let signingBytes = BoardPostPacket.signingBytes(
            postID: postID,
            geohash: normalizedGeohash,
            content: trimmed,
            authorSigningKey: signingKey,
            authorNickname: cleanNickname,
            createdAt: createdAt,
            expiresAt: expiresAt,
            flags: flags
        )
        guard let signature = transport.noiseSignData(signingBytes) else {
            SecureLogger.error("Board: failed to sign post", category: .session)
            return false
        }
        let post = BoardPostPacket(
            postID: postID,
            geohash: normalizedGeohash,
            content: trimmed,
            authorSigningKey: signingKey,
            authorNickname: cleanNickname,
            createdAt: createdAt,
            expiresAt: expiresAt,
            flags: flags,
            signature: signature
        )
        boardTransport?.sendBoardPayload(BoardWire.post(post).encode())

        // Nostr bridge: geohash posts also go out as kind-1 location notes so
        // online users see them. Remember the event id for merged deletes.
        if !normalizedGeohash.isEmpty, let eventID = publishToNostr(trimmed, normalizedGeohash, cleanNickname, expiresAt, urgent) {
            bridgedEventIDs[postID] = eventID
        }
        return true
    }

    /// Signs and broadcasts a tombstone for one of our own posts, and asks to
    /// delete its bridged Nostr copy. When the copy's event id is not known
    /// (after a relaunch), the copy is looked up among our own notes in
    /// `notesManager`, the notes manager for the post's geohash.
    @discardableResult
    func deletePost(_ post: BoardPostPacket, notesManager: LocationNotesManager?) -> Bool {
        guard isOwnPost(post) else { return false }
        let deletedAt = UInt64(max(0, now().timeIntervalSince1970) * 1000)
        let signingBytes = BoardTombstonePacket.signingBytes(postID: post.postID, deletedAt: deletedAt)
        guard let signature = transport.noiseSignData(signingBytes) else {
            SecureLogger.error("Board: failed to sign tombstone", category: .session)
            return false
        }
        let tombstone = BoardTombstonePacket(
            postID: post.postID,
            authorSigningKey: post.authorSigningKey,
            deletedAt: deletedAt,
            signature: signature
        )
        boardTransport?.sendBoardPayload(BoardWire.tombstone(tombstone).encode())

        // Merged delete: also retract the bridged Nostr copy. Search the
        // notes only when the exact event id is not known: after an exact
        // retraction, a search can only find another post's copy.
        guard !post.geohash.isEmpty else { return true }
        if let eventID = bridgedEventIDs.removeValue(forKey: post.postID) {
            deleteFromNostr(eventID, post.geohash)
        } else if let notesManager,
                  let copy = UnifiedNotices.bridgedCopy(
                      of: post,
                      in: notesManager.notes.filter { notesManager.isOwnNote($0) }
                  ) {
            notesManager.delete(note: copy)
        }
        return true
    }

    private static func livePublishToNostr(content: String, geohash: String, nickname: String, expiresAtMs: UInt64, urgent: Bool) -> String? {
        guard NetworkActivationService.shared.activationAllowed else {
            return nil
        }
        let relays = GeoRelayDirectory.shared.closestRelays(toGeohash: geohash, count: TransportConfig.nostrGeoRelayCount)
        guard !relays.isEmpty else {
            SecureLogger.debug("Board: no geo relays for \(geohash); skipping Nostr bridge", category: .session)
            return nil
        }
        do {
            let identity = try NostrIdentityBridge.shared.deriveIdentity(forGeohash: geohash)
            let event = try NostrProtocol.createGeohashTextNote(
                content: content,
                geohash: geohash,
                senderIdentity: identity,
                nickname: nickname,
                expiresAt: Date(timeIntervalSince1970: TimeInterval(expiresAtMs) / 1000),
                urgent: urgent
            )
            NostrRelayManager.shared.sendEvent(
                event,
                to: relays,
                // Board posts are location notes on the wire: authenticate
                // with the identity lazily derived from the event's own `g`
                // tag (Android: LocationNotesInitializer).
                authenticationIdentity: {
                    event.tags.first(where: { $0.count >= 2 && $0[0] == "g" })?
                        .dropFirst().first
                        .flatMap { try? NostrIdentityBridge.shared.deriveIdentity(forGeohash: $0) }
                }
            )
            return event.id
        } catch {
            SecureLogger.error("Board: failed to bridge post to Nostr: \(error)", category: .session)
            return nil
        }
    }

    private static func liveDeleteFromNostr(eventID: String, geohash: String) {
        // Retract locally right away so removing the board post doesn't
        // uncover the echoed kind-1 Nostr copy in UnifiedNotices.merge.
        LocationNotesPool.shared.retractEvent(id: eventID, geohash: geohash)
        let relays = GeoRelayDirectory.shared.closestRelays(toGeohash: geohash, count: TransportConfig.nostrGeoRelayCount)
        guard !relays.isEmpty else { return }
        do {
            let identity = try NostrIdentityBridge.shared.deriveIdentity(forGeohash: geohash)
            let deletion = try NostrProtocol.createDeleteEvent(
                ofEventID: eventID,
                senderIdentity: identity,
                geohash: geohash
            )
            NostrRelayManager.shared.sendEvent(
                deletion,
                to: relays,
                // Same `g`-tag rule as the post; a tag-less deletion resolves
                // to nil and stays fail-closed rather than using the account key.
                authenticationIdentity: {
                    deletion.tags.first(where: { $0.count >= 2 && $0[0] == "g" })?
                        .dropFirst().first
                        .flatMap { try? NostrIdentityBridge.shared.deriveIdentity(forGeohash: $0) }
                }
            )
        } catch {
            SecureLogger.error("Board: failed to delete bridged Nostr note: \(error)", category: .session)
        }
    }
}
