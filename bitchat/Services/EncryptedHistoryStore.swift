//
// EncryptedHistoryStore.swift
// bitchat
//
// Encrypted local persistence for private direct messages and private group
// chats, plus per-conversation disappearing message timers.
//
// Sealed with a 256-bit ChaChaPoly symmetric key stored in the Keychain on top
// of iOS FileProtectionType.completeUntilFirstUserAuthentication. Public mesh
// and geohash timelines are never stored here. Cleared synchronously on panic
// wipe or when switching to Stealth Mode.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import CryptoKit
import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

/// Per-conversation message retention window.
enum DisappearingTimer: String, Codable, CaseIterable, Identifiable, Equatable, Sendable {
    case off
    case hours24
    case days7
    case ephemeral

    var id: String { rawValue }

    /// Retention duration in seconds. `nil` means keep until cleared/wiped;
    /// `0` means RAM-only (never written to disk).
    var duration: TimeInterval? {
        switch self {
        case .off: return nil
        case .hours24: return 24 * 60 * 60
        case .days7: return 7 * 24 * 60 * 60
        case .ephemeral: return 0
        }
    }

    var shortLabel: String {
        switch self {
        case .off: return String(localized: "timer.short.off", defaultValue: "Off", comment: "Short label when disappearing messages are off")
        case .hours24: return String(localized: "timer.short.24h", defaultValue: "24h", comment: "Short label for 24-hour disappearing messages")
        case .days7: return String(localized: "timer.short.7d", defaultValue: "7d", comment: "Short label for 7-day disappearing messages")
        case .ephemeral: return String(localized: "timer.short.ephemeral", defaultValue: "RAM only", comment: "Short label for RAM-only ephemeral chat")
        }
    }

    var displayName: String {
        switch self {
        case .off: return String(localized: "timer.display.off", defaultValue: "Keep history", comment: "Menu label for keeping encrypted chat history")
        case .hours24: return String(localized: "timer.display.24h", defaultValue: "Disappear after 24 hours", comment: "Menu label for 24-hour disappearing messages")
        case .days7: return String(localized: "timer.display.7d", defaultValue: "Disappear after 7 days", comment: "Menu label for 7-day disappearing messages")
        case .ephemeral: return String(localized: "timer.display.ephemeral", defaultValue: "Ephemeral (don't save)", comment: "Menu label for RAM-only ephemeral messages")
        }
    }

    /// Privacy strictness rank used when reconciling timers across peer ID
    /// aliases: ephemeral (RAM-only) > 24h > 7d > off.
    var strictnessRank: Int {
        switch self {
        case .off: return 0
        case .days7: return 1
        case .hours24: return 2
        case .ephemeral: return 3
        }
    }

    /// Returns the stricter (more privacy-preserving) of two timers.
    static func stricter(_ lhs: DisappearingTimer, _ rhs: DisappearingTimer) -> DisappearingTimer {
        lhs.strictnessRank >= rhs.strictnessRank ? lhs : rhs
    }

    var iconName: String {
        switch self {
        case .off: return "clock.arrow.circlepath"
        case .hours24, .days7: return "timer"
        case .ephemeral: return "flame"
        }
    }
}

@Observable
@MainActor
final class EncryptedHistoryStore {
    /// A deleted message of one `nostr_` thread. It blocks that thread only,
    /// so deleting one identity's chat never hides another identity's copy
    /// of the same message ID.
    struct ThreadTombstone: Codable, Hashable, Sendable {
        let threadID: String
        let messageID: String
    }

    struct Snapshot: Codable, Equatable, Sendable {
        static let currentVersion = 1

        let version: Int
        var messagesByPeerID: [String: [BitchatMessage]]
        var timersByPeerID: [String: DisappearingTimer]
        var unreadPeerIDs: [String]
        var firstUnreadMessageIDByPeerID: [String: String]
        var nostrKeyMapping: [String: String]
        var geoDMGeohashByPeerID: [String: String]
        var nostrWireModesByPubkey: [String: String]
        var sentReadReceipts: [String]
        /// The subset of `sentReadReceipts` whose READ was withheld, never sent.
        var withheldReadReceipts: [String]
        /// Handled reads in `nostr_` threads, per thread.
        var scopedReadReceipts: [ScopedReadReceipt]
        /// The subset of `scopedReadReceipts` whose READ was withheld.
        var scopedWithheldReadReceipts: [ScopedReadReceipt]
        /// BitChat message IDs pre-inserted via NSE push handoff that still owe
        /// their initial Nostr `DELIVERED` ACK once live relay replay arrives.
        var pendingPushHandoffAckIDs: [String]
        /// Deleted message IDs of mesh and Noise-key threads.
        var deletedMessageIDs: [String]
        /// Deleted messages of `nostr_` threads, per thread.
        var deletedThreadMessages: [ThreadTombstone]
        var deletedBeforeByKey: [String: Date]

        init(
            version: Int = currentVersion,
            messagesByPeerID: [String: [BitchatMessage]] = [:],
            timersByPeerID: [String: DisappearingTimer] = [:],
            unreadPeerIDs: [String] = [],
            firstUnreadMessageIDByPeerID: [String: String] = [:],
            nostrKeyMapping: [String: String] = [:],
            geoDMGeohashByPeerID: [String: String] = [:],
            nostrWireModesByPubkey: [String: String] = [:],
            sentReadReceipts: [String] = [],
            withheldReadReceipts: [String] = [],
            scopedReadReceipts: [ScopedReadReceipt] = [],
            scopedWithheldReadReceipts: [ScopedReadReceipt] = [],
            pendingPushHandoffAckIDs: [String] = [],
            deletedMessageIDs: [String] = [],
            deletedThreadMessages: [ThreadTombstone] = [],
            deletedBeforeByKey: [String: Date] = [:]
        ) {
            self.version = version
            self.messagesByPeerID = messagesByPeerID
            self.timersByPeerID = timersByPeerID
            self.unreadPeerIDs = unreadPeerIDs
            self.firstUnreadMessageIDByPeerID = firstUnreadMessageIDByPeerID
            self.nostrKeyMapping = nostrKeyMapping
            self.geoDMGeohashByPeerID = geoDMGeohashByPeerID
            self.nostrWireModesByPubkey = nostrWireModesByPubkey
            self.sentReadReceipts = sentReadReceipts
            self.withheldReadReceipts = withheldReadReceipts
            self.scopedReadReceipts = scopedReadReceipts
            self.scopedWithheldReadReceipts = scopedWithheldReadReceipts
            self.pendingPushHandoffAckIDs = pendingPushHandoffAckIDs
            self.deletedMessageIDs = deletedMessageIDs
            self.deletedThreadMessages = deletedThreadMessages
            self.deletedBeforeByKey = deletedBeforeByKey
        }

        private enum CodingKeys: String, CodingKey {
            case version
            case messagesByPeerID
            case timersByPeerID
            case unreadPeerIDs
            case firstUnreadMessageIDByPeerID
            case nostrKeyMapping
            case geoDMGeohashByPeerID
            case nostrWireModesByPubkey
            case sentReadReceipts
            case withheldReadReceipts
            case scopedReadReceipts
            case scopedWithheldReadReceipts
            case pendingPushHandoffAckIDs
            case deletedMessageIDs
            case deletedThreadMessages
            case deletedBeforeByKey
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.version = try container.decode(Int.self, forKey: .version)
            self.messagesByPeerID = try container.decode([String: [BitchatMessage]].self, forKey: .messagesByPeerID)
            self.timersByPeerID = try container.decode([String: DisappearingTimer].self, forKey: .timersByPeerID)
            self.unreadPeerIDs = try container.decode([String].self, forKey: .unreadPeerIDs)
            self.firstUnreadMessageIDByPeerID = try container.decodeIfPresent([String: String].self, forKey: .firstUnreadMessageIDByPeerID) ?? [:]
            self.nostrKeyMapping = try container.decode([String: String].self, forKey: .nostrKeyMapping)
            self.geoDMGeohashByPeerID = try container.decodeIfPresent([String: String].self, forKey: .geoDMGeohashByPeerID) ?? [:]
            self.nostrWireModesByPubkey = try container.decodeIfPresent([String: String].self, forKey: .nostrWireModesByPubkey) ?? [:]
            self.sentReadReceipts = try container.decodeIfPresent([String].self, forKey: .sentReadReceipts) ?? []
            self.withheldReadReceipts = try container.decodeIfPresent([String].self, forKey: .withheldReadReceipts) ?? []
            self.scopedReadReceipts = try container.decodeIfPresent(
                [ScopedReadReceipt].self, forKey: .scopedReadReceipts
            ) ?? []
            self.scopedWithheldReadReceipts = try container.decodeIfPresent(
                [ScopedReadReceipt].self, forKey: .scopedWithheldReadReceipts
            ) ?? []
            self.pendingPushHandoffAckIDs = try container.decodeIfPresent(
                [String].self, forKey: .pendingPushHandoffAckIDs
            ) ?? []
            self.deletedMessageIDs = try container.decodeIfPresent([String].self, forKey: .deletedMessageIDs) ?? []
            self.deletedThreadMessages = try container.decodeIfPresent(
                [ThreadTombstone].self, forKey: .deletedThreadMessages
            ) ?? []
            self.deletedBeforeByKey = try container.decodeIfPresent([String: Date].self, forKey: .deletedBeforeByKey) ?? [:]
            if !container.contains(.scopedReadReceipts) {
                movePlainReadRecordsIntoNostrThreads()
            }
        }

        /// One-time step for a snapshot written before `nostr_` threads had
        /// their own READ records. A plain record whose message sits only in
        /// `nostr_` threads moves into those threads. A plain record whose
        /// message also sits in a mesh or Noise-key thread stays plain,
        /// because that thread may be the one that was read.
        private mutating func movePlainReadRecordsIntoNostrThreads() {
            var threadIDsByMessageID: [String: [String]] = [:]
            var plainThreadMessageIDs = Set<String>()
            for (rawPeerID, messages) in messagesByPeerID {
                let threadID = ScopedReadReceipt.threadID(for: PeerID(str: rawPeerID))
                for message in messages {
                    if let threadID {
                        threadIDsByMessageID[message.id, default: []].append(threadID)
                    } else {
                        plainThreadMessageIDs.insert(message.id)
                    }
                }
            }
            let withheld = Set(withheldReadReceipts)
            var moved = Set<String>()
            for messageID in sentReadReceipts where !plainThreadMessageIDs.contains(messageID) {
                guard let threadIDs = threadIDsByMessageID[messageID] else { continue }
                moved.insert(messageID)
                for threadID in threadIDs {
                    let record = ScopedReadReceipt(threadID: threadID, messageID: messageID)
                    scopedReadReceipts.append(record)
                    if withheld.contains(messageID) {
                        scopedWithheldReadReceipts.append(record)
                    }
                }
            }
            sentReadReceipts.removeAll { moved.contains($0) }
            withheldReadReceipts.removeAll { moved.contains($0) }
        }

        var isEmpty: Bool {
            messagesByPeerID.values.allSatisfy(\.isEmpty)
                && timersByPeerID.isEmpty
                && deletedMessageIDs.isEmpty
                && deletedThreadMessages.isEmpty
                && deletedBeforeByKey.isEmpty
        }
    }

    nonisolated static let maxMessagesPerConversation = 500
    nonisolated static let maxDeletedMessageIDs = 512
    nonisolated static let maxPendingPushHandoffAckIDs = 256
    nonisolated static let deletedTombstoneTTL: TimeInterval = 7 * 24 * 60 * 60
    private nonisolated static let encryptionKeyName = "privateHistoryEncryptionKey"
    private nonisolated static let sealingAAD = Data("bitchat.private-history.v1".utf8)
    #if os(iOS)
    nonisolated static let protectedDataDidBecomeAvailableNotification = UIApplication.protectedDataDidBecomeAvailableNotification
    #else
    nonisolated static let protectedDataDidBecomeAvailableNotification = Notification.Name("UIApplicationProtectedDataDidBecomeAvailable")
    #endif

    private(set) var timers: [PeerID: DisappearingTimer] = [:]
    /// Count of conversations currently configured with a positive disappearing
    /// duration (`.hours24` / `.days7`) so expiration scheduling short-circuits in O(1).
    @ObservationIgnored private(set) var activePositiveTimerCount: Int = 0
    @ObservationIgnored private var deletedMessageIDs: [String] = []
    @ObservationIgnored private var deletedMessageIDSet: Set<String> = []
    @ObservationIgnored private var deletedThreadMessages: [ThreadTombstone] = []
    @ObservationIgnored private var deletedThreadMessageSet: Set<ThreadTombstone> = []
    @ObservationIgnored private var deletedBeforeByKey: [String: Date] = [:]

    /// Thread-safe generation token shared between `@MainActor` callers and
    /// `AppSupportFileStore.ioQueue` so a panic wipe provably invalidates any
    /// in-flight reads AND queued writes.
    private final class GenerationGate: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64 = 0

        func current() -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        @discardableResult
        func bump() -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            value &+= 1
            return value
        }

        func matches(_ expected: UInt64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return value == expected
        }
    }

    @ObservationIgnored private let keychain: KeychainManagerProtocol
    @ObservationIgnored private let fileStore: AppSupportFileStore
    @ObservationIgnored private let onTimerBecameEphemeral: () -> Void
    @ObservationIgnored private let persistenceEnabledProvider: () -> Bool
    @ObservationIgnored private nonisolated let notificationCenter: NotificationCenter
    @ObservationIgnored private nonisolated(unsafe) var protectedDataObserver: NSObjectProtocol?
    @ObservationIgnored private let readData: (@Sendable (URL) throws -> Data)?
    @ObservationIgnored private var cachedKey: SymmetricKey?
    /// True when the keychain refused to delete the key. New history is not
    /// saved under that key; every later save and unlock tries the delete again.
    @ObservationIgnored private var keyScrubPending = false
    /// True when a transient Keychain or disk failure prevented reading durable
    /// data at launch (e.g. `.completeFileProtection` EPERM or locked Keychain).
    /// Refuses to overwrite durable history until protected data is available.
    private var loadUnavailable = false {
        didSet { syncPendingTimerLoad() }
    }
    var isLoadUnavailable: Bool { loadUnavailable }
    /// True while a cold-launch or unlock-recovery `loadAsync` is in flight so
    /// early saves never overwrite unread durable history before restoration completes.
    private(set) var isLoadInFlight = false {
        didSet { syncPendingTimerLoad() }
    }
    /// True while durable disappearing timers have not finished loading (cold-launch
    /// async read in flight or transient protected-data lock failure) so privacy
    /// checks can fail closed until persisted timers are known.
    private(set) var hasPendingTimerLoad = false

    private func syncPendingTimerLoad() {
        let pending = isLoadInFlight || loadUnavailable
        if hasPendingTimerLoad != pending {
            hasPendingTimerLoad = pending
        }
    }
    /// Set when a `save(...)` arrives while `isLoadInFlight` is true so the
    /// caller can flush the merged/new state once `loadAsync` settles (even
    /// when the disk file did not exist yet).
    @ObservationIgnored private var deferredSaveDuringLoad = false
    /// Set when a `save(...)` arrives while `loadUnavailable` is true so unlock
    /// recovery flushes reconciled in-memory messages immediately.
    @ObservationIgnored private var deferredSaveWhileUnavailable = false
    /// Fallback snapshot captured when standalone callers invoke `save(...)`
    /// while `loadUnavailable` is true without a `ChatViewModel` recovery hook.
    @ObservationIgnored private var pendingUnavailableSnapshot: Snapshot?
    /// Invoked on `@MainActor` when protected data becomes available after a
    /// locked-screen load/save failure and `loadAsync` succeeds.
    @ObservationIgnored var onProtectedDataRecovery: (@MainActor (Snapshot?, Bool) -> Void)?
    /// Lifecycle gate bumped on wipe/clear to cancel in-flight loads & writes.
    @ObservationIgnored private let generationGate = GenerationGate()
    /// Load-only gate bumped when a synchronous flush supersedes an in-flight `loadAsync`.
    @ObservationIgnored private let loadGate = GenerationGate()
    /// Write-only coalescing gate bumped on each save so newer off-main
    /// encodes supersede stale queued writes without cancelling an active load.
    @ObservationIgnored private let writeGate = GenerationGate()

    init(
        keychain: KeychainManagerProtocol,
        persistsToDisk: Bool = true,
        fileURL: URL? = nil,
        onTimerBecameEphemeral: @escaping () -> Void = {},
        persistenceEnabledProvider: @escaping () -> Bool = { PrivacyModeSettings.persistPrivateHistory },
        notificationCenter: NotificationCenter = .default,
        readData: (@Sendable (URL) throws -> Data)? = nil
    ) {
        self.keychain = keychain
        self.fileStore = AppSupportFileStore(
            persistsToDisk: persistsToDisk,
            fileURL: fileURL,
            subdirectory: "history",
            fileName: "private-chats.sealed",
            protection: .untilFirstUserAuthentication,
            useDedicatedHistoryQueue: true
        )
        self.onTimerBecameEphemeral = onTimerBecameEphemeral
        self.persistenceEnabledProvider = persistenceEnabledProvider
        self.notificationCenter = notificationCenter
        self.readData = readData
        self.protectedDataObserver = notificationCenter.addObserver(
            forName: Self.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.retryLoadAfterProtectedDataAvailable()
            }
        }
    }

    deinit {
        if let protectedDataObserver {
            notificationCenter.removeObserver(protectedDataObserver)
        }
    }

    // MARK: - Timers

    func timer(for peerID: PeerID) -> DisappearingTimer {
        timers[peerID] ?? .off
    }

    /// `true` when media of this chat must not go to disk: the chat is RAM-only,
    /// or the timers are not loaded yet and every timer still reads `.off`.
    func requiresMemoryOnlyMedia(for peerID: PeerID) -> Bool {
        isLoadInFlight || loadUnavailable || timer(for: peerID).duration == 0
    }

    private static func isPositiveDuration(_ timer: DisappearingTimer) -> Bool {
        guard let duration = timer.duration else { return false }
        return duration > 0
    }

    func setTimer(_ timer: DisappearingTimer, for peerID: PeerID) {
        let previous = self.timer(for: peerID)
        let becameEphemeral = timer == .ephemeral && previous != .ephemeral
        let wasPositive = Self.isPositiveDuration(previous)
        let isPositive = Self.isPositiveDuration(timer)
        if wasPositive != isPositive {
            activePositiveTimerCount += isPositive ? 1 : -1
        }
        if timer == .off {
            timers.removeValue(forKey: peerID)
        } else {
            timers[peerID] = timer
        }
        if becameEphemeral {
            onTimerBecameEphemeral()
        }
    }

    /// Returns `true` when the currently selected private/group conversation is
    /// RAM-only (`.ephemeral`), or when any `.ephemeral` conversation currently
    /// holds in-memory messages (whose latest preview appears in the Chats inbox).
    /// Also `true` while persisted timers are not loaded yet: until then every
    /// timer reads `.off`, so this fails closed.
    func hasActiveEphemeralChat(in conversations: ConversationStore) -> Bool {
        if hasPendingTimerLoad {
            return true
        }
        if let selected = conversations.selectedPrivatePeerID,
           timer(for: selected) == .ephemeral {
            return true
        }
        for (id, conversation) in conversations.conversationsByID {
            guard !conversation.messages.isEmpty,
                  case .direct(let handle) = id else { continue }
            if timer(for: handle.routingPeerID) == .ephemeral {
                return true
            }
        }
        return false
    }

    /// Moves a disappearing timer when a conversation migrates from one peer ID
    /// alias to another (e.g. full 64-hex Noise key ↔ 16-hex short mesh ID),
    /// keeping the stricter timer when both aliases already have settings so
    /// RAM-only or short-retention messages can never silently lose protection.
    func migrateTimer(from oldPeerID: PeerID, to newPeerID: PeerID) {
        guard oldPeerID != newPeerID else { return }
        let oldTimer = timer(for: oldPeerID)
        let newTimer = timer(for: newPeerID)
        if Self.isPositiveDuration(oldTimer) {
            activePositiveTimerCount -= 1
        }
        timers.removeValue(forKey: oldPeerID)
        let merged = DisappearingTimer.stricter(oldTimer, newTimer)
        setTimer(merged, for: newPeerID)
    }

    /// Reconciles the destination peer ID's timer with the source peer ID's
    /// timer without removing the source (used for partial migrations).
    func reconcileTimer(from sourcePeerID: PeerID, to destinationPeerID: PeerID) {
        guard sourcePeerID != destinationPeerID else { return }
        let merged = DisappearingTimer.stricter(timer(for: sourcePeerID), timer(for: destinationPeerID))
        setTimer(merged, for: destinationPeerID)
    }

    // MARK: - Deletion Tombstones (Prevent Nostr Replay Resurrection)

    /// `messageIDs` are deleted messages of mesh and Noise-key threads;
    /// `threadMessages` are deleted messages of `nostr_` threads.
    func recordDeletedPrivateMessages(
        messageIDs: [String],
        threadMessages: [ThreadTombstone] = [],
        keys: [String],
        deletedAt: Date = Date()
    ) {
        for id in messageIDs where !id.isEmpty {
            if deletedMessageIDSet.insert(id).inserted {
                deletedMessageIDs.append(id)
            }
        }
        if deletedMessageIDs.count > Self.maxDeletedMessageIDs {
            let overflow = deletedMessageIDs.count - Self.maxDeletedMessageIDs
            let removed = deletedMessageIDs.prefix(overflow)
            deletedMessageIDs.removeFirst(overflow)
            for id in removed {
                deletedMessageIDSet.remove(id)
            }
        }
        recordDeletedThreadMessages(threadMessages)
        for rawKey in keys {
            let key = rawKey.lowercased()
            guard !key.isEmpty else { continue }
            if let existing = deletedBeforeByKey[key] {
                if deletedAt > existing {
                    deletedBeforeByKey[key] = deletedAt
                }
            } else {
                deletedBeforeByKey[key] = deletedAt
            }
        }
    }

    private func recordDeletedThreadMessages(_ threadMessages: [ThreadTombstone]) {
        for tombstone in threadMessages where !tombstone.messageID.isEmpty {
            if deletedThreadMessageSet.insert(tombstone).inserted {
                deletedThreadMessages.append(tombstone)
            }
        }
        if deletedThreadMessages.count > Self.maxDeletedMessageIDs {
            let overflow = deletedThreadMessages.count - Self.maxDeletedMessageIDs
            for tombstone in deletedThreadMessages.prefix(overflow) {
                deletedThreadMessageSet.remove(tombstone)
            }
            deletedThreadMessages.removeFirst(overflow)
        }
    }

    func isDeletedPrivateMessage(
        messageID: String,
        peerID: PeerID,
        senderPubkey: String?,
        timestamp: Date
    ) -> Bool {
        // A `nostr_` thread checks only its own deleted messages, and other
        // threads only the plain list: deleting one identity's chat must not
        // hide another identity's copy of the same message ID.
        if let threadID = ScopedReadReceipt.threadID(for: peerID) {
            if deletedThreadMessageSet.contains(ThreadTombstone(threadID: threadID, messageID: messageID)) {
                return true
            }
        } else if deletedMessageIDSet.contains(messageID) {
            return true
        }
        let candidateKeys: [String] = [
            peerID.id.lowercased(),
            senderPubkey?.lowercased()
        ].compactMap { $0 }
        for key in candidateKeys {
            if let cutoff = deletedBeforeByKey[key], timestamp <= cutoff {
                return true
            }
        }
        return false
    }

    // MARK: - Load & Save

    /// Synchronous loader for lifecycle flushes and tests (`Data(contentsOf:)` on `@MainActor`).
    /// Production cold launch must use `loadAsync(now:completion:)`.
    internal func load(now: Date = Date()) -> Snapshot? {
        guard persistenceEnabledProvider() else {
            return nil
        }
        guard let fileURL = fileStore.fileURL else {
            return nil
        }
        fileStore.drainPendingWrites()

        let sealedBytes: Data
        do {
            if let readData {
                sealedBytes = try readData(fileURL)
            } else {
                sealedBytes = try Data(contentsOf: fileURL)
            }
        } catch {
            if AppSupportFileStore.isMissingFileError(error) {
                loadUnavailable = false
                return nil
            }
            loadUnavailable = true
            SecureLogger.warning("Private history unreadable; deferring writes: \(error)", category: .security)
            return nil
        }

        guard let key = resolveExistingKey() else {
            loadUnavailable = true
            return nil
        }

        return decodeAndPrune(sealedBytes: sealedBytes, key: key, now: now)
    }

    /// Reads, decrypts, decodes, and prunes the sealed history file entirely off
    /// the main thread, delivering only the finished snapshot on `@MainActor`.
    func loadAsync(now: Date = Date(), completion: @escaping @MainActor @Sendable (Snapshot?) -> Void) {
        loadAsyncWithOutcome(now: now) { snapshot, _ in
            completion(snapshot)
        }
    }

    /// Reads, decrypts, decodes, and prunes the sealed history file off the main
    /// thread and reports whether disk state is authoritative (`shouldPruneOrphans`
    /// is true only for `.empty` and `.loaded`, never for transient locked/error states).
    func loadAsyncWithOutcome(
        now: Date = Date(),
        completion: @escaping @MainActor @Sendable (Snapshot?, _ shouldPruneOrphans: Bool) -> Void
    ) {
        guard let fileURL = fileStore.fileURL else {
            completion(nil, false)
            return
        }
        guard persistenceEnabledProvider() else {
            // Versions up to 2.2.3 kept the key when the user chose Stealth Mode
            // or turned local history off, and a delete can have failed.
            clearDiskFileOnly()
            scrubKey()
            completion(nil, false)
            return
        }
        let generation = generationGate.current()
        let loadGeneration = loadGate.current()
        let gate = generationGate
        let existingCachedKey = cachedKey
        let keychainRef = keychain
        let customReadData = readData
        let testCacheDirectory = TestEnvironment.isRunningTests
            ? BlossomMediaCacheTestScope.directoryOverride
            : nil
        isLoadInFlight = true
        let handleReadResult: @Sendable (Result<Data?, Error>) -> Void = { [weak self] result in
            enum OffMainOutcome {
                case empty
                case loaded(Snapshot, [EncryptedRemoteMediaDescriptor], SymmetricKey)
                case unavailable(Error)
                case keyUnavailable
                case failed
            }

            let outcome: OffMainOutcome = {
                guard gate.matches(generation) else { return .empty }
                switch result {
                case .success(nil):
                    return .empty
                case .success(let sealedBytes?):
                    let resolvedKey: SymmetricKey?
                    if let existingCachedKey {
                        resolvedKey = existingCachedKey
                    } else {
                        switch keychainRef.getIdentityKeyWithResult(forKey: Self.encryptionKeyName) {
                        case .success(let keyData) where keyData.count == 32:
                            resolvedKey = SymmetricKey(data: keyData)
                        case .success, .itemNotFound:
                            resolvedKey = nil
                        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
                            return .keyUnavailable
                        }
                    }
                    guard let key = resolvedKey else { return .failed }
                    do {
                        var plaintext = try Self.openSealedHistory(sealedBytes, using: key)
                        defer { Self.wipe(&plaintext) }
                        let decoded = try JSONDecoder().decode(Snapshot.self, from: plaintext)
                            .movingLocationThreadsToGeohashKeys()
                        let (pruned, orphanedMedia) = Self.pruneSnapshotCollectingOrphanedMedia(decoded, now: now)
                        return .loaded(pruned, orphanedMedia, key)
                    } catch {
                        SecureLogger.error("Failed to decrypt or decode private history: \(error)", category: .security)
                        return .failed
                    }
                case .failure(let error):
                    if AppSupportFileStore.isMissingFileError(error) {
                        return .empty
                    }
                    return .unavailable(error)
                }
            }()

            Task { @MainActor [weak self] in
                guard let self, self.generationGate.matches(generation) else {
                    completion(nil, false)
                    return
                }
                guard self.loadGate.matches(loadGeneration) else {
                    if case .loaded(let pruned, _, _) = outcome {
                        completion(pruned, false)
                    } else {
                        completion(nil, false)
                    }
                    return
                }
                guard self.persistenceEnabledProvider() else {
                    self.isLoadInFlight = false
                    completion(nil, false)
                    return
                }
                let runWithTestCacheScope: (@MainActor () -> Void) -> Void = { body in
                    if let testCacheDirectory {
                        BlossomMediaCacheTestScope.$directoryOverride.withValue(testCacheDirectory) {
                            MainActor.assumeIsolated {
                                body()
                            }
                        }
                    } else {
                        body()
                    }
                }
                switch outcome {
                case .empty:
                    self.loadUnavailable = false
                    self.isLoadInFlight = false
                    runWithTestCacheScope {
                        completion(nil, true)
                    }
                case .loaded(let pruned, let orphanedMedia, let key):
                    self.cachedKey = key
                    self.loadUnavailable = false
                    self.applyLoadedTimers(pruned.timersByPeerID)
                    self.applyLoadedTombstones(
                        messageIDs: pruned.deletedMessageIDs,
                        threadMessages: pruned.deletedThreadMessages,
                        beforeByKey: pruned.deletedBeforeByKey
                    )
                    // Publish readiness only after installing persisted timers.
                    self.isLoadInFlight = false
                    runWithTestCacheScope {
                        for descriptor in orphanedMedia {
                            BlossomMediaService.shared.invalidateEncryptedMediaCache(for: descriptor)
                        }
                        completion(pruned, true)
                    }
                case .unavailable(let error):
                    self.loadUnavailable = true
                    self.isLoadInFlight = false
                    SecureLogger.warning("Private history unreadable; deferring writes: \(error)", category: .security)
                    completion(nil, false)
                case .keyUnavailable:
                    self.loadUnavailable = true
                    self.isLoadInFlight = false
                    SecureLogger.warning("Private history key unavailable; deferring load/save", category: .security)
                    completion(nil, false)
                case .failed:
                    self.loadUnavailable = true
                    self.isLoadInFlight = false
                    completion(nil, false)
                }
            }
        }
        if let customReadData {
            fileStore.performOffMain {
                do {
                    handleReadResult(.success(try customReadData(fileURL)))
                } catch {
                    handleReadResult(.failure(error))
                }
            }
        } else {
            fileStore.readRawAsync(completion: handleReadResult)
        }
    }

    /// Retries loading `private-chats.sealed` once iOS protected data becomes
    /// available after a locked-screen background wake (`EPERM` or locked Keychain),
    /// reconciling any live messages sent or received while locked.
    func retryLoadAfterProtectedDataAvailable(
        now: Date = Date(),
        onFinished: (@MainActor @Sendable () -> Void)? = nil
    ) {
        retryKeyScrubIfPending()
        guard loadUnavailable, !isLoadInFlight else {
            onFinished?()
            return
        }
        guard persistenceEnabledProvider() else {
            loadUnavailable = false
            deferredSaveWhileUnavailable = false
            pendingUnavailableSnapshot = nil
            clearDiskFileOnly()
            onFinished?()
            return
        }
        guard fileStore.fileURL != nil else {
            loadUnavailable = false
            deferredSaveWhileUnavailable = false
            pendingUnavailableSnapshot = nil
            onFinished?()
            return
        }
        loadAsyncWithOutcome(now: now) { [weak self] snapshot, shouldPruneOrphans in
            defer { onFinished?() }
            guard let self, shouldPruneOrphans, !self.loadUnavailable else { return }
            let hadDeferredSave = self.consumeDeferredSaveWhileUnavailable() || self.consumeDeferredSaveDuringLoad()
            let pendingSnapshot = self.pendingUnavailableSnapshot
            self.pendingUnavailableSnapshot = nil
            if let recovery = self.onProtectedDataRecovery {
                recovery(snapshot, hadDeferredSave)
            } else if let pendingSnapshot {
                let merged = Self.mergeSnapshots(disk: snapshot, live: pendingSnapshot, timers: self.timers, now: now)
                self.persistSnapshot(merged, synchronous: false)
            }
        }
    }

    private func decodeAndPrune(sealedBytes: Data, key: SymmetricKey, now: Date) -> Snapshot? {
        do {
            var plaintext = try Self.openSealedHistory(sealedBytes, using: key)
            defer { Self.wipe(&plaintext) }
            let decoded = try JSONDecoder().decode(Snapshot.self, from: plaintext)
                .movingLocationThreadsToGeohashKeys()
            let (pruned, orphanedMedia) = Self.pruneSnapshotCollectingOrphanedMedia(decoded, now: now)
            for descriptor in orphanedMedia {
                BlossomMediaService.shared.invalidateEncryptedMediaCache(for: descriptor)
            }
            loadUnavailable = false
            applyLoadedTimers(pruned.timersByPeerID)
            applyLoadedTombstones(
                messageIDs: pruned.deletedMessageIDs,
                threadMessages: pruned.deletedThreadMessages,
                beforeByKey: pruned.deletedBeforeByKey
            )
            return pruned
        } catch {
            loadUnavailable = true
            SecureLogger.error("Failed to decrypt or decode private history: \(error)", category: .security)
            return nil
        }
    }

    /// Completes any in-flight `loadAsync` synchronously on `@MainActor` so a
    /// lifecycle flush (`synchronous: true`) can merge existing on-disk history
    /// before sealing without double-applying the async callback later.
    func completePendingLoadSynchronously(now: Date = Date()) -> Snapshot? {
        guard isLoadInFlight else { return nil }
        loadGate.bump()
        isLoadInFlight = false
        let snapshot = load(now: now)
        if !loadUnavailable {
            deferredSaveDuringLoad = false
            deferredSaveWhileUnavailable = false
            pendingUnavailableSnapshot = nil
        }
        return snapshot
    }

    /// Seals and persists private conversations + disappearing timers to disk.
    /// Removes the file if persistence is disabled or the sanitized snapshot is empty.
    /// Pass `synchronous: true` on lifecycle boundaries (`background` / `terminate`)
    /// so the queued I/O write lands on disk before the call returns.
    func save(
        from store: ConversationStore,
        nostrKeyMapping: [PeerID: String],
        geoDMGeohashByPeerID: [PeerID: String] = [:],
        nostrWireModesByPubkey: [String: String] = [:],
        sentReadReceipts: Set<String> = [],
        withheldReadReceipts: Set<String> = [],
        scopedReadReceipts: Set<ScopedReadReceipt> = [],
        scopedWithheldReadReceipts: Set<ScopedReadReceipt> = [],
        pendingPushHandoffAckIDs: Set<String> = [],
        now: Date = Date(),
        synchronous: Bool = false
    ) {
        guard persistenceEnabledProvider() else {
            clearDiskFileOnly()
            retryKeyScrubIfPending()
            return
        }
        guard !loadUnavailable else {
            deferredSaveWhileUnavailable = true
            if onProtectedDataRecovery == nil {
                pendingUnavailableSnapshot = buildSnapshot(
                    from: store,
                    nostrKeyMapping: nostrKeyMapping,
                    geoDMGeohashByPeerID: geoDMGeohashByPeerID,
                    nostrWireModesByPubkey: nostrWireModesByPubkey,
                    sentReadReceipts: sentReadReceipts,
                    withheldReadReceipts: withheldReadReceipts,
                    scopedReadReceipts: scopedReadReceipts,
                    scopedWithheldReadReceipts: scopedWithheldReadReceipts,
                    pendingPushHandoffAckIDs: pendingPushHandoffAckIDs,
                    now: now
                )
            }
            SecureLogger.warning("Skipping private history save while prior load was unavailable", category: .security)
            return
        }
        if isLoadInFlight {
            guard synchronous else {
                deferredSaveDuringLoad = true
                SecureLogger.warning("Deferring private history save while initial load is in flight", category: .security)
                return
            }
            let diskSnapshot = completePendingLoadSynchronously(now: now)
            guard !loadUnavailable else {
                deferredSaveWhileUnavailable = true
                if onProtectedDataRecovery == nil {
                    pendingUnavailableSnapshot = buildSnapshot(
                        from: store,
                        nostrKeyMapping: nostrKeyMapping,
                        geoDMGeohashByPeerID: geoDMGeohashByPeerID,
                        nostrWireModesByPubkey: nostrWireModesByPubkey,
                        sentReadReceipts: sentReadReceipts,
                        withheldReadReceipts: withheldReadReceipts,
                        scopedReadReceipts: scopedReadReceipts,
                        scopedWithheldReadReceipts: scopedWithheldReadReceipts,
                        pendingPushHandoffAckIDs: pendingPushHandoffAckIDs,
                        now: now
                    )
                }
                SecureLogger.warning("Skipping synchronous private history save while load became unavailable", category: .security)
                return
            }
            guard fileStore.fileURL != nil else { return }
            let liveSnapshot = buildSnapshot(
                from: store,
                nostrKeyMapping: nostrKeyMapping,
                geoDMGeohashByPeerID: geoDMGeohashByPeerID,
                nostrWireModesByPubkey: nostrWireModesByPubkey,
                sentReadReceipts: sentReadReceipts,
                withheldReadReceipts: withheldReadReceipts,
                scopedReadReceipts: scopedReadReceipts,
                scopedWithheldReadReceipts: scopedWithheldReadReceipts,
                pendingPushHandoffAckIDs: pendingPushHandoffAckIDs,
                now: now
            )
            let merged = Self.mergeSnapshots(disk: diskSnapshot, live: liveSnapshot, timers: timers, now: now)
            persistSnapshot(merged, synchronous: true)
            return
        }
        guard fileStore.fileURL != nil else { return }

        let snapshot = buildSnapshot(
            from: store,
            nostrKeyMapping: nostrKeyMapping,
            geoDMGeohashByPeerID: geoDMGeohashByPeerID,
            nostrWireModesByPubkey: nostrWireModesByPubkey,
            sentReadReceipts: sentReadReceipts,
            withheldReadReceipts: withheldReadReceipts,
            scopedReadReceipts: scopedReadReceipts,
            scopedWithheldReadReceipts: scopedWithheldReadReceipts,
            pendingPushHandoffAckIDs: pendingPushHandoffAckIDs,
            now: now
        )
        persistSnapshot(snapshot, synchronous: synchronous)
    }

    private func buildSnapshot(
        from store: ConversationStore,
        nostrKeyMapping: [PeerID: String],
        geoDMGeohashByPeerID: [PeerID: String],
        nostrWireModesByPubkey: [String: String],
        sentReadReceipts: Set<String>,
        withheldReadReceipts: Set<String>,
        scopedReadReceipts: Set<ScopedReadReceipt>,
        scopedWithheldReadReceipts: Set<ScopedReadReceipt>,
        pendingPushHandoffAckIDs: Set<String>,
        now: Date
    ) -> Snapshot {
        var messagesByPeerID: [String: [BitchatMessage]] = [:]
        var unreadPeerIDs: [String] = []
        var firstUnreadMessageIDByPeerID: [String: String] = [:]
        var mappedKeys: [String: String] = [:]
        var mappedGeohashes: [String: String] = [:]
        let trackPendingHandoffIDs = !pendingPushHandoffAckIDs.isEmpty
        let trackPlainReadIDs = !sentReadReceipts.isEmpty || !withheldReadReceipts.isEmpty
        let trackScopedReadIDs = !scopedReadReceipts.isEmpty || !scopedWithheldReadReceipts.isEmpty
        var persistedMessageIDs = Set<String>()
        var plainThreadIDs = Set<String>()
        var persistedIDsByThreadID: [String: Set<String>] = [:]

        for (id, conversation) in store.conversationsByID {
            guard case .direct(let handle) = id else { continue }
            let peerID = handle.routingPeerID
            let rawPeerID = peerID.id
            let chatTimer = timer(for: peerID)
            guard chatTimer != .ephemeral else { continue }

            let retained = Self.filterMessages(conversation.messages, timer: chatTimer, now: now)
            guard !retained.isEmpty else { continue }

            let isBoundedFull = retained.count == conversation.messages.count && retained.count <= Self.maxMessagesPerConversation
            let bounded = retained.count > Self.maxMessagesPerConversation
                ? Array(retained.suffix(Self.maxMessagesPerConversation))
                : retained
            let scopedThreadID = ScopedReadReceipt.threadID(for: peerID)
            let recordPlain = trackPlainReadIDs && scopedThreadID == nil
            let recordScoped = trackScopedReadIDs && scopedThreadID != nil
            if trackPendingHandoffIDs || recordPlain || recordScoped {
                var scopedThreadMessageIDs: Set<String>? = recordScoped ? Set<String>(minimumCapacity: bounded.count) : nil
                for message in bounded {
                    if trackPendingHandoffIDs {
                        persistedMessageIDs.insert(message.id)
                    }
                    if recordPlain {
                        plainThreadIDs.insert(message.id)
                    }
                    if recordScoped {
                        scopedThreadMessageIDs?.insert(message.id)
                    }
                }
                if let scopedThreadID, let scopedThreadMessageIDs {
                    persistedIDsByThreadID[scopedThreadID] = scopedThreadMessageIDs
                }
            }
            // `BitchatMessage` is a `Sendable` value type, so `bounded` is
            // already an isolated snapshot safe for off-main encoding.
            messagesByPeerID[rawPeerID] = bounded

            if conversation.isUnread {
                unreadPeerIDs.append(rawPeerID)
                if let firstUnreadID = conversation.firstUnreadMessageID {
                    let hasFirstUnread: Bool
                    if isBoundedFull {
                        hasFirstUnread = conversation.containsMessage(withID: firstUnreadID)
                    } else {
                        hasFirstUnread = bounded.contains { $0.id == firstUnreadID }
                    }
                    if hasFirstUnread {
                        firstUnreadMessageIDByPeerID[rawPeerID] = firstUnreadID
                    }
                }
            }
            if let nostrKey = nostrKeyMapping[peerID] {
                mappedKeys[rawPeerID] = nostrKey
            }
            if let geohash = geoDMGeohashByPeerID[peerID] {
                mappedGeohashes[rawPeerID] = geohash
            }
        }

        var timersByPeerID: [String: DisappearingTimer] = [:]
        for (peerID, timer) in timers where timer != .off {
            timersByPeerID[peerID.id] = timer
        }

        // Only seal read-receipt IDs for retained non-ephemeral messages so
        // RAM-only or disappeared chats never leak message IDs onto disk.
        // Plain records belong to mesh and Noise-key threads only.
        let retainedReadReceipts = sentReadReceipts.isEmpty ? [] : sentReadReceipts.intersection(plainThreadIDs).sorted()
        let retainedWithheldReceipts = withheldReadReceipts.isEmpty ? [] : withheldReadReceipts.intersection(plainThreadIDs).sorted()
        // Thread records are kept only while their own thread is saved
        // with the message.
        let retainedScopedReceipts = scopedReadReceipts.isEmpty ? [] : ScopedReadReceipt.sorted(ScopedReadReceipt.retained(
            Array(scopedReadReceipts), messageIDsByThreadID: persistedIDsByThreadID
        ))
        let retainedScopedWithheld = scopedWithheldReadReceipts.isEmpty ? [] : ScopedReadReceipt.sorted(ScopedReadReceipt.retained(
            Array(scopedWithheldReadReceipts), messageIDsByThreadID: persistedIDsByThreadID
        ))
        let retainedPendingPushHandoffAcks = pendingPushHandoffAckIDs.isEmpty ? [] : Array(
            pendingPushHandoffAckIDs.intersection(persistedMessageIDs).sorted()
                .suffix(Self.maxPendingPushHandoffAckIDs)
        )

        let cutoff = now.addingTimeInterval(-Self.deletedTombstoneTTL)
        let activeDeletedBefore = deletedBeforeByKey.filter { $0.value >= cutoff }
        let retainedPubkeys = Set(mappedKeys.values.map { $0.lowercased() })
        let keptWireModes = nostrWireModesByPubkey.filter { retainedPubkeys.contains($0.key.lowercased()) }

        return Snapshot(
            messagesByPeerID: messagesByPeerID,
            timersByPeerID: timersByPeerID,
            unreadPeerIDs: unreadPeerIDs,
            firstUnreadMessageIDByPeerID: firstUnreadMessageIDByPeerID,
            nostrKeyMapping: mappedKeys,
            geoDMGeohashByPeerID: mappedGeohashes,
            nostrWireModesByPubkey: keptWireModes,
            sentReadReceipts: retainedReadReceipts,
            withheldReadReceipts: retainedWithheldReceipts,
            scopedReadReceipts: retainedScopedReceipts,
            scopedWithheldReadReceipts: retainedScopedWithheld,
            pendingPushHandoffAckIDs: retainedPendingPushHandoffAcks,
            deletedMessageIDs: deletedMessageIDs,
            deletedThreadMessages: deletedThreadMessages,
            deletedBeforeByKey: activeDeletedBefore
        )
    }

    /// Returns and clears whether a save was deferred while `loadAsync` was in flight.
    func consumeDeferredSaveDuringLoad() -> Bool {
        let wasDeferred = deferredSaveDuringLoad
        deferredSaveDuringLoad = false
        return wasDeferred && !loadUnavailable
    }

    private func consumeDeferredSaveWhileUnavailable() -> Bool {
        let wasDeferred = deferredSaveWhileUnavailable
        deferredSaveWhileUnavailable = false
        return wasDeferred && !loadUnavailable
    }

    /// Crypto-shreds persisted history on disk and deletes the Keychain
    /// encryption key while keeping in-memory timer preferences intact
    /// (e.g., when switching to Stealth Mode). Returning to Everyday Mode later
    /// generates a fresh 256-bit key on the next save.
    func clearPersistedHistory() {
        generationGate.bump()
        loadGate.bump()
        isLoadInFlight = false
        deferredSaveDuringLoad = false
        deferredSaveWhileUnavailable = false
        pendingUnavailableSnapshot = nil
        loadUnavailable = false
        deletedMessageIDs.removeAll()
        deletedMessageIDSet.removeAll()
        deletedThreadMessages.removeAll()
        deletedThreadMessageSet.removeAll()
        deletedBeforeByKey.removeAll()
        clearDiskFileOnly()
        scrubKey()
    }

    /// Panic wipe: destroys disk file, Keychain encryption key, and timer state.
    func wipe() {
        generationGate.bump()
        loadGate.bump()
        isLoadInFlight = false
        deferredSaveDuringLoad = false
        deferredSaveWhileUnavailable = false
        pendingUnavailableSnapshot = nil
        loadUnavailable = false
        timers.removeAll()
        activePositiveTimerCount = 0
        deletedMessageIDs.removeAll()
        deletedMessageIDSet.removeAll()
        deletedThreadMessages.removeAll()
        deletedThreadMessageSet.removeAll()
        deletedBeforeByKey.removeAll()
        fileStore.removeIgnoringErrors()
        scrubKey()
    }

    private func scrubKey() {
        cachedKey = nil
        keyScrubPending = !keychain.deleteIdentityKey(forKey: Self.encryptionKeyName)
        if keyScrubPending {
            SecureLogger.warning("Private history key could not be deleted; trying again later", category: .security)
        }
    }

    private func retryKeyScrubIfPending() {
        guard keyScrubPending else { return }
        scrubKey()
    }

    private func applyLoadedTombstones(
        messageIDs: [String],
        threadMessages: [ThreadTombstone],
        beforeByKey: [String: Date]
    ) {
        for id in messageIDs where !id.isEmpty {
            if deletedMessageIDSet.insert(id).inserted {
                deletedMessageIDs.append(id)
            }
        }
        if deletedMessageIDs.count > Self.maxDeletedMessageIDs {
            let overflow = deletedMessageIDs.count - Self.maxDeletedMessageIDs
            let removed = deletedMessageIDs.prefix(overflow)
            deletedMessageIDs.removeFirst(overflow)
            for id in removed {
                deletedMessageIDSet.remove(id)
            }
        }
        recordDeletedThreadMessages(threadMessages)
        for (key, date) in beforeByKey {
            let normalized = key.lowercased()
            if let existing = deletedBeforeByKey[normalized] {
                deletedBeforeByKey[normalized] = max(existing, date)
            } else {
                deletedBeforeByKey[normalized] = date
            }
        }
    }

    // MARK: - Expiration Filtering

    nonisolated static func prunedSnapshot(_ snapshot: Snapshot, now: Date) -> Snapshot {
        let (pruned, orphanedMedia) = pruneSnapshotCollectingOrphanedMedia(snapshot, now: now)
        if !orphanedMedia.isEmpty {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    for descriptor in orphanedMedia {
                        BlossomMediaService.removeCachedDecryptedFile(for: descriptor)
                    }
                }
            } else {
                Task { @MainActor in
                    for descriptor in orphanedMedia {
                        BlossomMediaService.removeCachedDecryptedFile(for: descriptor)
                    }
                }
            }
        }
        return pruned
    }

    private nonisolated static func pruneSnapshotCollectingOrphanedMedia(
        _ snapshot: Snapshot,
        now: Date
    ) -> (snapshot: Snapshot, orphanedDescriptors: [EncryptedRemoteMediaDescriptor]) {
        var prunedMessages: [String: [BitchatMessage]] = [:]
        var validUnread: [String] = []
        var validFirstUnread: [String: String] = [:]
        let unreadSet = Set(snapshot.unreadPeerIDs)
        var droppedMessages: [BitchatMessage] = []

        for (rawPeerID, messages) in snapshot.messagesByPeerID {
            let timer = snapshot.timersByPeerID[rawPeerID] ?? .off
            guard timer != .ephemeral else {
                droppedMessages.append(contentsOf: messages)
                continue
            }
            let retained = filterMessages(messages, timer: timer, now: now)
            if retained.count < messages.count {
                let retainedIDs = Set(retained.map(\.id))
                droppedMessages.append(contentsOf: messages.filter { !retainedIDs.contains($0.id) })
            }
            guard !retained.isEmpty else { continue }
            let bounded: [BitchatMessage]
            if retained.count > maxMessagesPerConversation {
                let overflow = retained.count - maxMessagesPerConversation
                droppedMessages.append(contentsOf: retained.prefix(overflow))
                bounded = Array(retained.suffix(maxMessagesPerConversation))
            } else {
                bounded = retained
            }
            prunedMessages[rawPeerID] = bounded
            if unreadSet.contains(rawPeerID) {
                validUnread.append(rawPeerID)
                if let savedAnchorID = snapshot.firstUnreadMessageIDByPeerID[rawPeerID],
                   bounded.contains(where: { $0.id == savedAnchorID }) {
                    validFirstUnread[rawPeerID] = savedAnchorID
                }
            }
        }

        var orphanedDescriptors: [EncryptedRemoteMediaDescriptor] = []
        if !droppedMessages.isEmpty {
            var survivingCacheKeys = Set<String>()
            for messages in prunedMessages.values {
                for message in messages {
                    if let descriptor = EncryptedRemoteMedia.parseMarker(from: message.content),
                       let cacheKey = BlossomMediaService.decryptedCacheKey(for: descriptor) {
                        survivingCacheKeys.insert(cacheKey)
                    }
                }
            }
            var seenRemovedKeys = Set<String>()
            for message in droppedMessages {
                if let descriptor = EncryptedRemoteMedia.parseMarker(from: message.content),
                   let cacheKey = BlossomMediaService.decryptedCacheKey(for: descriptor) {
                    if !survivingCacheKeys.contains(cacheKey),
                       seenRemovedKeys.insert(cacheKey).inserted {
                        orphanedDescriptors.append(descriptor)
                    }
                }
            }
        }

        let activeTimers = snapshot.timersByPeerID.filter { $0.value != .off }
        let keptKeys = snapshot.nostrKeyMapping.filter { prunedMessages[$0.key] != nil }
        let keptGeohashes = snapshot.geoDMGeohashByPeerID.filter { prunedMessages[$0.key] != nil }
        let keptPubkeys = Set(keptKeys.values.map { $0.lowercased() })
        let keptWireModes = snapshot.nostrWireModesByPubkey.filter { keptPubkeys.contains($0.key.lowercased()) }
        // Plain records belong to mesh and Noise-key threads only.
        let retainedPlainIDs = ScopedReadReceipt.plainThreadMessageIDs(prunedMessages)
        let keptReadReceipts = snapshot.sentReadReceipts.filter { retainedPlainIDs.contains($0) }
        let keptWithheldReceipts = snapshot.withheldReadReceipts.filter { retainedPlainIDs.contains($0) }
        let retainedIDsByThreadID = prunedMessages.mapValues { Set($0.map(\.id)) }
        let keptScopedReceipts = ScopedReadReceipt.retained(
            snapshot.scopedReadReceipts, messageIDsByThreadID: retainedIDsByThreadID
        )
        let keptScopedWithheld = ScopedReadReceipt.retained(
            snapshot.scopedWithheldReadReceipts, messageIDsByThreadID: retainedIDsByThreadID
        )
        let retainedAllMessageIDs = Set(prunedMessages.values.flatMap { $0.map(\.id) })
        let keptPendingPushHandoffAcks = Array(
            snapshot.pendingPushHandoffAckIDs
                .filter { retainedAllMessageIDs.contains($0) }
                .suffix(maxPendingPushHandoffAckIDs)
        )
        let tombstoneCutoff = now.addingTimeInterval(-deletedTombstoneTTL)
        let keptDeletedBefore = snapshot.deletedBeforeByKey.filter { $0.value >= tombstoneCutoff }
        let keptDeletedIDs = snapshot.deletedMessageIDs.count > maxDeletedMessageIDs
            ? Array(snapshot.deletedMessageIDs.suffix(maxDeletedMessageIDs))
            : snapshot.deletedMessageIDs
        let keptDeletedThreadMessages = Array(snapshot.deletedThreadMessages.suffix(maxDeletedMessageIDs))

        let pruned = Snapshot(
            version: Snapshot.currentVersion,
            messagesByPeerID: prunedMessages,
            timersByPeerID: activeTimers,
            unreadPeerIDs: validUnread,
            firstUnreadMessageIDByPeerID: validFirstUnread,
            nostrKeyMapping: keptKeys,
            geoDMGeohashByPeerID: keptGeohashes,
            nostrWireModesByPubkey: keptWireModes,
            sentReadReceipts: keptReadReceipts,
            withheldReadReceipts: keptWithheldReceipts,
            scopedReadReceipts: keptScopedReceipts,
            scopedWithheldReadReceipts: keptScopedWithheld,
            pendingPushHandoffAckIDs: keptPendingPushHandoffAcks,
            deletedMessageIDs: keptDeletedIDs,
            deletedThreadMessages: keptDeletedThreadMessages,
            deletedBeforeByKey: keptDeletedBefore
        )
        return (pruned, orphanedDescriptors)
    }

    private static func mergeSnapshots(
        disk: Snapshot?,
        live: Snapshot,
        timers: [PeerID: DisappearingTimer],
        now: Date
    ) -> Snapshot {
        guard let disk else { return prunedSnapshot(live, now: now) }
        var timersByPeerID: [String: DisappearingTimer] = [:]
        for (peerID, timer) in timers where timer != .off {
            timersByPeerID[peerID.id] = timer
        }
        for (rawID, timer) in disk.timersByPeerID where timer != .off {
            timersByPeerID[rawID] = DisappearingTimer.stricter(timersByPeerID[rawID] ?? .off, timer)
        }
        for (rawID, timer) in live.timersByPeerID where timer != .off {
            timersByPeerID[rawID] = DisappearingTimer.stricter(timersByPeerID[rawID] ?? .off, timer)
        }

        var mergedKeys = disk.nostrKeyMapping
        for (k, v) in live.nostrKeyMapping { mergedKeys[k] = v }
        var mergedGeo = disk.geoDMGeohashByPeerID
        for (k, v) in live.geoDMGeohashByPeerID { mergedGeo[k] = v }
        var mergedModes = disk.nostrWireModesByPubkey
        for (k, v) in live.nostrWireModesByPubkey { mergedModes[k] = v }

        var seenDeletedIDs = Set<String>()
        let mergedDeletedIDs = (disk.deletedMessageIDs + live.deletedMessageIDs).filter {
            !$0.isEmpty && seenDeletedIDs.insert($0).inserted
        }
        var mergedDeletedBefore = disk.deletedBeforeByKey
        for (k, v) in live.deletedBeforeByKey {
            let normalized = k.lowercased()
            mergedDeletedBefore[normalized] = max(mergedDeletedBefore[normalized] ?? .distantPast, v)
        }

        var seenThreadTombstones = Set<ThreadTombstone>()
        let mergedDeletedThreadMessages = (disk.deletedThreadMessages + live.deletedThreadMessages)
            .filter { seenThreadTombstones.insert($0).inserted }

        let allPeerIDs = Set(disk.messagesByPeerID.keys).union(live.messagesByPeerID.keys)
        var mergedMessages: [String: [BitchatMessage]] = [:]
        for rawID in allPeerIDs {
            let threadID = ScopedReadReceipt.threadID(for: PeerID(str: rawID))
            let peerCutoff = mergedDeletedBefore[rawID.lowercased()]
            let pubkeyCutoff = mergedKeys[rawID].flatMap { mergedDeletedBefore[$0.lowercased()] }
            var byID: [String: BitchatMessage] = [:]
            var ordered: [BitchatMessage] = []
            for msg in (disk.messagesByPeerID[rawID] ?? []) + (live.messagesByPeerID[rawID] ?? []) {
                if let threadID {
                    if seenThreadTombstones.contains(ThreadTombstone(threadID: threadID, messageID: msg.id)) { continue }
                } else if seenDeletedIDs.contains(msg.id) {
                    continue
                }
                if let peerCutoff, msg.timestamp <= peerCutoff { continue }
                if let pubkeyCutoff, msg.timestamp <= pubkeyCutoff { continue }
                if let existing = byID[msg.id] {
                    if !Conversation.shouldSkipStatusUpdate(current: existing.deliveryStatus, new: msg.deliveryStatus) {
                        byID[msg.id] = existing.withDeliveryStatus(msg.deliveryStatus)
                    }
                } else {
                    byID[msg.id] = msg
                    ordered.append(msg)
                }
            }
            ordered.sort { $0.timestamp < $1.timestamp }
            let retained = ordered.compactMap { byID[$0.id] }
            if !retained.isEmpty {
                mergedMessages[rawID] = retained
            }
        }

        let mergedUnread = Array(Set(disk.unreadPeerIDs).union(live.unreadPeerIDs))
            .filter { mergedMessages[$0] != nil }
        var mergedFirstUnread: [String: String] = [:]
        for rawID in mergedUnread {
            let ordered = mergedMessages[rawID] ?? []
            let diskAnchor = disk.firstUnreadMessageIDByPeerID[rawID]
            let liveAnchor = live.firstUnreadMessageIDByPeerID[rawID]
            let diskIdx = diskAnchor.flatMap { id in ordered.firstIndex(where: { $0.id == id }) }
            let liveIdx = liveAnchor.flatMap { id in ordered.firstIndex(where: { $0.id == id }) }
            switch (diskIdx, liveIdx) {
            case let (d?, l?):
                mergedFirstUnread[rawID] = d <= l ? diskAnchor : liveAnchor
            case (_?, nil):
                mergedFirstUnread[rawID] = diskAnchor
            case (nil, _?):
                mergedFirstUnread[rawID] = liveAnchor
            case (nil, nil):
                break
            }
        }
        let mergedReceipts = Array(Set(disk.sentReadReceipts).union(live.sentReadReceipts)).sorted()
        let mergedWithheld = Array(Set(disk.withheldReadReceipts).union(live.withheldReadReceipts)).sorted()
        let mergedScoped = ScopedReadReceipt.sorted(Set(disk.scopedReadReceipts).union(live.scopedReadReceipts))
        let mergedScopedWithheld = ScopedReadReceipt.sorted(
            Set(disk.scopedWithheldReadReceipts).union(live.scopedWithheldReadReceipts)
        )
        let mergedPendingPushHandoffAcks = Array(
            Set(disk.pendingPushHandoffAckIDs).union(live.pendingPushHandoffAckIDs)
        ).sorted()

        return prunedSnapshot(
            Snapshot(
                messagesByPeerID: mergedMessages,
                timersByPeerID: timersByPeerID,
                unreadPeerIDs: mergedUnread,
                firstUnreadMessageIDByPeerID: mergedFirstUnread,
                nostrKeyMapping: mergedKeys,
                geoDMGeohashByPeerID: mergedGeo,
                nostrWireModesByPubkey: mergedModes,
                sentReadReceipts: mergedReceipts,
                withheldReadReceipts: mergedWithheld,
                scopedReadReceipts: mergedScoped,
                scopedWithheldReadReceipts: mergedScopedWithheld,
                pendingPushHandoffAckIDs: mergedPendingPushHandoffAcks,
                deletedMessageIDs: mergedDeletedIDs,
                deletedThreadMessages: mergedDeletedThreadMessages,
                deletedBeforeByKey: mergedDeletedBefore
            ),
            now: now
        )
    }

    nonisolated static func filterMessages(
        _ messages: [BitchatMessage],
        timer: DisappearingTimer,
        now: Date
    ) -> [BitchatMessage] {
        switch timer {
        case .off:
            return messages
        case .ephemeral:
            return []
        case .hours24, .days7:
            guard let duration = timer.duration else { return messages }
            let cutoff = now.addingTimeInterval(-duration)
            return messages.filter { $0.timestamp >= cutoff }
        }
    }

    // MARK: - Internals

    private func applyLoadedTimers(_ stored: [String: DisappearingTimer]) {
        var introducedEphemeral = false
        for (rawPeerID, timer) in stored where timer != .off {
            let peerID = PeerID(str: rawPeerID)
            let previous = timers[peerID] ?? .off
            let next = previous == .off ? timer : DisappearingTimer.stricter(previous, timer)
            let wasPositive = Self.isPositiveDuration(previous)
            let isPositive = Self.isPositiveDuration(next)
            if wasPositive != isPositive {
                activePositiveTimerCount += isPositive ? 1 : -1
            }
            timers[peerID] = next
            if next == .ephemeral && previous != .ephemeral {
                introducedEphemeral = true
            }
        }
        if introducedEphemeral {
            onTimerBecameEphemeral()
        }
    }

    private func clearDiskFileOnly() {
        fileStore.removeIgnoringErrors()
    }

    private func persistSnapshot(_ snapshot: Snapshot, synchronous: Bool) {
        guard fileStore.fileURL != nil else { return }
        // Advance writeGate so any older still-queued off-main encode/seal
        // becomes a no-op (latest-wins coalescing) without cancelling loads.
        let expectedLifecycle = generationGate.current()
        let expectedWrite = writeGate.bump()
        let lifecycleGate = generationGate
        let coalescingGate = writeGate
        let shouldExecute: @Sendable () -> Bool = {
            lifecycleGate.matches(expectedLifecycle) && coalescingGate.matches(expectedWrite)
        }
        if snapshot.isEmpty {
            fileStore.removeOffMain(shouldExecute: shouldExecute)
            if synchronous {
                fileStore.drainPendingWrites()
            }
            return
        }
        guard let key = resolveOrCreateKey() else {
            if loadUnavailable {
                deferredSaveWhileUnavailable = true
                if onProtectedDataRecovery == nil {
                    pendingUnavailableSnapshot = snapshot
                }
            }
            return
        }
        let store = fileStore
        // Move multi-MB JSONEncoder().encode + ChaChaPoly.seal completely off @MainActor.
        fileStore.performOffMain { [weak self] in
            guard shouldExecute() else { return }
            do {
                var plaintext = try JSONEncoder().encode(snapshot)
                defer { Self.wipe(&plaintext) }
                guard shouldExecute() else { return }
                let sealed = try ChaChaPoly.seal(plaintext, using: key, authenticating: Self.sealingAAD)
                guard shouldExecute() else { return }
                try store.writeRaw(sealed.combined)
            } catch {
                SecureLogger.error("Failed to seal and persist private history: \(error)", category: .security)
                if !AppSupportFileStore.isMissingFileError(error) {
                    Task { @MainActor [weak self] in
                        guard let self, lifecycleGate.matches(expectedLifecycle) else { return }
                        self.loadUnavailable = true
                        self.deferredSaveWhileUnavailable = true
                        if self.onProtectedDataRecovery == nil {
                            self.pendingUnavailableSnapshot = snapshot
                        }
                    }
                }
            }
        }
        if synchronous {
            fileStore.drainPendingWrites()
        }
    }

    private func resolveExistingKey() -> SymmetricKey? {
        if let cachedKey {
            return cachedKey
        }
        switch keychain.getIdentityKeyWithResult(forKey: Self.encryptionKeyName) {
        case .success(let data) where data.count == 32:
            let key = SymmetricKey(data: data)
            cachedKey = key
            return key
        case .success, .itemNotFound:
            return nil
        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
            loadUnavailable = true
            SecureLogger.warning("Private history key unavailable; deferring load/save", category: .security)
            return nil
        }
    }

    private func resolveOrCreateKey() -> SymmetricKey? {
        retryKeyScrubIfPending()
        guard !keyScrubPending else { return nil }
        if let cachedKey {
            return cachedKey
        }
        switch keychain.getIdentityKeyWithResult(forKey: Self.encryptionKeyName) {
        case .success(let data) where data.count == 32:
            let key = SymmetricKey(data: data)
            cachedKey = key
            return key
        case .success, .itemNotFound:
            let newKey = SymmetricKey(size: .bits256)
            var raw = newKey.withUnsafeBytes { Data($0) }
            defer { Self.wipe(&raw) }
            guard keychain.saveIdentityKey(raw, forKey: Self.encryptionKeyName) else {
                SecureLogger.error("Failed to save private history key in keychain", category: .security)
                return nil
            }
            cachedKey = newKey
            return newKey
        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
            loadUnavailable = true
            SecureLogger.warning("Private history key unavailable; skipping write", category: .security)
            return nil
        }
    }

    private nonisolated static func openSealedHistory(
        _ sealedBytes: Data,
        using key: SymmetricKey
    ) throws -> Data {
        let sealedBox = try ChaChaPoly.SealedBox(combined: sealedBytes)
        do {
            return try ChaChaPoly.open(sealedBox, using: key, authenticating: sealingAAD)
        } catch {
            // Seamless read migration for pre-existing `private-chats.sealed`
            // files sealed without explicit domain-separated AAD.
            return try ChaChaPoly.open(sealedBox, using: key)
        }
    }

    nonisolated private static func wipe(_ data: inout Data) {
        data.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress, raw.count > 0 {
                _ = memset_s(base, raw.count, 0, raw.count)
            }
        }
        data = Data()
    }
}

extension EncryptedHistoryStore.Snapshot {
    /// Older builds stored a location DM thread under `PeerID(nostr_: pubkey)`,
    /// the key that an account DM thread with the same pubkey also uses. Moves
    /// each such thread (it has a geohash binding) to its geohash key, so the
    /// two identities never share a thread.
    func movingLocationThreadsToGeohashKeys() -> Self {
        var moved = self
        for (rawPeerID, geohash) in geoDMGeohashByPeerID {
            guard let pubkey = nostrKeyMapping[rawPeerID],
                  PeerID(str: rawPeerID) == PeerID(nostr_: pubkey) else { continue }
            moved.moveThread(from: PeerID(str: rawPeerID), to: PeerID(nostr_: pubkey, geohash: geohash))
        }
        return moved
    }

    private mutating func moveThread(from source: PeerID, to destination: PeerID) {
        let old = source.id
        let new = destination.id
        if let messages = messagesByPeerID.removeValue(forKey: old) {
            // Incoming rows carry the thread key as their sender.
            let rekeyed = messages.map { message in
                message.senderPeerID == source ? message.withSenderPeerID(destination) : message
            }
            if let existing = messagesByPeerID[new] {
                var seenIDs = Set<String>()
                messagesByPeerID[new] = (existing + rekeyed)
                    .filter { seenIDs.insert($0.id).inserted }
                    .sorted { $0.timestamp < $1.timestamp }
            } else {
                messagesByPeerID[new] = rekeyed
            }
        }
        if let timer = timersByPeerID.removeValue(forKey: old) {
            timersByPeerID[new] = DisappearingTimer.stricter(timersByPeerID[new] ?? .off, timer)
        }
        if unreadPeerIDs.contains(old) {
            unreadPeerIDs.removeAll { $0 == old || $0 == new }
            unreadPeerIDs.append(new)
        }
        nostrKeyMapping[new] = nostrKeyMapping.removeValue(forKey: old)
        geoDMGeohashByPeerID[new] = geoDMGeohashByPeerID.removeValue(forKey: old)
        if let cutoff = deletedBeforeByKey.removeValue(forKey: old) {
            deletedBeforeByKey[new] = max(deletedBeforeByKey[new] ?? cutoff, cutoff)
        }
    }
}
