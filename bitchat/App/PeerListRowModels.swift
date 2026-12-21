//
// PeerListRowModels.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import Observation
import SwiftUI


struct MeshPeerRow: Identifiable, Equatable {
    let peerID: PeerID
    let displayName: String
    let isMe: Bool
    let hasUnread: Bool
    let isBlocked: Bool
    let isFavorite: Bool
    let isConnected: Bool
    let isReachable: Bool
    let isNostrAvailable: Bool
    let encryptionStatus: EncryptionStatus
    let showsVerifiedBadgeWhenOffline: Bool
    /// Vouched-for by someone I verified, without an explicit verification of
    /// mine — rendered as the unfilled seal (verified gets the filled one).
    let showsVouchedBadge: Bool

    var id: String { peerID.id }
}

/// What a mesh row may claim about its peer. Identity trust and the live
/// session are separate facts: a verified fingerprint outlives the session it
/// was checked in, so the seal must never be worded as encryption.
extension MeshPeerRow {
    /// On the mesh right now, directly or relayed. The roster also keeps
    /// offline friends and contacts reachable only over Nostr.
    var isOnMesh: Bool { !isMe && (isConnected || isReachable) }

    var showsVerifiedSeal: Bool {
        !isMe && !isBlocked && (encryptionStatus == .noiseVerified || showsVerifiedBadgeWhenOffline)
    }

    /// The live session state, or nil when the row has none to report.
    var visibleSessionStatus: EncryptionStatus? {
        guard !isMe, !isBlocked, encryptionStatus != .noHandshake else { return nil }
        return encryptionStatus
    }
}

struct GeohashPersonRow: Identifiable, Equatable {
    let id: String
    let displayName: String
    let isMe: Bool
    let isTeleported: Bool
    let isBlocked: Bool
}

struct GroupChatRow: Identifiable, Equatable {
    let peerID: PeerID
    let name: String
    let memberCount: Int
    let isCreator: Bool
    let hasUnread: Bool

    var id: String { peerID.id }
}

/// A direct conversation whose person is NOT in any roster above it. Without
/// this section, a DM from a passerby became unreachable the moment they went
/// offline: the roster filters to connected/reachable/mutual-favorite, the
/// header envelope only exists while unread, and /msg can't resolve offline
/// strangers — the thread was still in memory with no row anywhere in the UI.
struct RecentChatRow: Identifiable, Equatable {
    let peerID: PeerID
    let displayName: String
    let hasUnread: Bool
    let lastActivity: Date

    var id: String { peerID.id }
}

/// Thread-safe in-memory cache for a `UserDefaults.standard` string-set key so
/// hot inbox rebuilds avoid repeated defaults decoding. Custom `UserDefaults`
/// instances (used by isolated tests) bypass the cache.
private final class LockedDefaultsKeySetCache: @unchecked Sendable {
    private let storageKey: String
    private let lock = NSLock()
    private var standardCache: Set<String>?

    init(storageKey: String) {
        self.storageKey = storageKey
    }

    func keys(in defaults: UserDefaults) -> Set<String> {
        guard defaults === UserDefaults.standard else {
            return Set(defaults.stringArray(forKey: storageKey) ?? [])
        }
        lock.lock()
        defer { lock.unlock() }
        if let cached = standardCache {
            return cached
        }
        let loaded = Set(defaults.stringArray(forKey: storageKey) ?? [])
        standardCache = loaded
        return loaded
    }

    func persist(_ keys: Set<String>, in defaults: UserDefaults) {
        if defaults === UserDefaults.standard {
            lock.lock()
            standardCache = keys
            lock.unlock()
        }
        defaults.set(Array(keys).sorted(), forKey: storageKey)
    }

    func clear(in defaults: UserDefaults) {
        if defaults === UserDefaults.standard {
            lock.lock()
            standardCache = []
            lock.unlock()
        }
        defaults.removeObject(forKey: storageKey)
    }
}

/// Shared UserDefaults-backed string-set helper for pinned/muted inbox keys.
private extension LockedDefaultsKeySetCache {
    @discardableResult
    func toggle(_ key: String, in defaults: UserDefaults) -> Bool {
        var current = keys(in: defaults)
        let nowPresent: Bool
        if current.contains(key) {
            current.remove(key)
            nowPresent = false
        } else {
            current.insert(key)
            nowPresent = true
        }
        persist(current, in: defaults)
        return nowPresent
    }

    func remove(_ key: String, in defaults: UserDefaults) {
        var current = keys(in: defaults)
        guard current.remove(key) != nil else { return }
        persist(current, in: defaults)
    }
}

/// Persists pinned chat keys for the Chats inbox. Cleared on panic wipe.
enum InboxPinnedChats {
    static let storageKey = "inbox.pinnedChatKeys"
    private static let cache = LockedDefaultsKeySetCache(storageKey: storageKey)

    static func pinnedKeys(in defaults: UserDefaults = .standard) -> Set<String> {
        cache.keys(in: defaults)
    }

    static func isPinned(_ key: String, in defaults: UserDefaults = .standard) -> Bool {
        pinnedKeys(in: defaults).contains(key)
    }

    @discardableResult
    static func toggle(_ key: String, in defaults: UserDefaults = .standard) -> Bool {
        cache.toggle(key, in: defaults)
    }

    static func unpin(_ key: String, in defaults: UserDefaults = .standard) {
        cache.remove(key, in: defaults)
    }

    static func clear(in defaults: UserDefaults = .standard) {
        cache.clear(in: defaults)
    }
}

/// Persists muted chat keys for the Chats inbox. Cleared on panic wipe.
enum InboxMutedChats {
    static let storageKey = "inbox.mutedChatKeys"
    static let didChangeNotification = Notification.Name("bitchat.inboxMutedChatsDidChange")
    private static let cache = LockedDefaultsKeySetCache(storageKey: storageKey)

    static func mutedKeys(in defaults: UserDefaults = .standard) -> Set<String> {
        cache.keys(in: defaults)
    }

    static func isMuted(_ key: String, in defaults: UserDefaults = .standard) -> Bool {
        mutedKeys(in: defaults).contains(key)
    }

    @discardableResult
    static func toggle(_ key: String, in defaults: UserDefaults = .standard) -> Bool {
        let result = cache.toggle(key, in: defaults)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
        return result
    }

    static func unmute(_ key: String, in defaults: UserDefaults = .standard) {
        cache.remove(key, in: defaults)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    static func clear(in defaults: UserDefaults = .standard) {
        cache.clear(in: defaults)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }
}

/// Unified row for the Inbox-first Chats tab: combines private groups,
/// mutual friends, and any active DM threads in pinned + recency order.
struct InboxChatRow: Identifiable, Equatable {
    enum Reachability: Equatable {
        case meshConnected
        case meshReachable
        case nostr
        case offline
        case group
    }

    let peerID: PeerID
    let pinKey: String
    let displayName: String
    let subtitle: String
    let lastActivity: Date?
    let hasUnread: Bool
    let isPinned: Bool
    let isMuted: Bool
    let isGroup: Bool
    let memberCount: Int
    let isFavorite: Bool
    let reachability: Reachability
    let disappearingTimer: DisappearingTimer

    var id: String { peerID.id }
}

/// Eligible contact that can be added to a private encrypted group
/// (connected over BLE mesh or reachable via Nostr with a pinned signing key).
struct GroupInviteCandidate: Identifiable, Equatable {
    let peerID: PeerID
    let fingerprint: String
    let displayName: String
    let isMeshConnected: Bool
    let isNostrReachable: Bool

    var id: String { fingerprint }
}
