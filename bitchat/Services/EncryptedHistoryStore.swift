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
import Synchronization
#if os(iOS)
import UIKit
#endif


@Observable
@MainActor
final class EncryptedHistoryStore {
    nonisolated static let deletedTombstoneTTL: TimeInterval = 7 * 24 * 60 * 60
    nonisolated static let encryptionKeyName = "privateHistoryEncryptionKey"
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
    @ObservationIgnored var deletedMessageIDs: [String] = []
    @ObservationIgnored private var deletedMessageIDSet: Set<String> = []
    @ObservationIgnored var deletedThreadMessages: [ThreadTombstone] = []
    @ObservationIgnored private var deletedThreadMessageSet: Set<ThreadTombstone> = []
    @ObservationIgnored var deletedBeforeByKey: [String: Date] = [:]

    /// Thread-safe generation token shared between `@MainActor` callers and
    /// `AppSupportFileStore.ioQueue` so a panic wipe provably invalidates any
    /// in-flight reads AND queued writes.
    final class GenerationGate: Sendable {
        private let value = Mutex<UInt64>(0)

        func current() -> UInt64 {
            value.withLock { $0 }
        }

        @discardableResult
        func bump() -> UInt64 {
            value.withLock { current in
                current &+= 1
                return current
            }
        }

        func matches(_ expected: UInt64) -> Bool {
            value.withLock { $0 == expected }
        }
    }

    @ObservationIgnored let keychain: KeychainManagerProtocol
    @ObservationIgnored let fileStore: AppSupportFileStore
    @ObservationIgnored let sealedStore: SealedFileStore
    @ObservationIgnored private let onTimerBecameEphemeral: () -> Void
    @ObservationIgnored private let persistenceEnabledProvider: () -> Bool
    @ObservationIgnored private nonisolated let notificationCenter: NotificationCenter
    @ObservationIgnored private nonisolated(unsafe) var protectedDataObserver: NSObjectProtocol?
    @ObservationIgnored private let readData: (@Sendable (URL) throws -> Data)?
    @ObservationIgnored var cachedKey: SymmetricKey?
    /// True when a transient Keychain or disk failure prevented reading durable
    /// data at launch (e.g. `.completeFileProtection` EPERM or locked Keychain).
    /// Refuses to overwrite durable history until protected data is available.
    var loadUnavailable = false {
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
    @ObservationIgnored var deferredSaveWhileUnavailable = false
    /// Fallback snapshot captured when standalone callers invoke `save(...)`
    /// while `loadUnavailable` is true without a `ChatViewModel` recovery hook.
    @ObservationIgnored var pendingUnavailableSnapshot: Snapshot?
    /// Messages that a load dropped as expired and that name a local media
    /// file. The store cannot delete those files itself; the owner takes the
    /// messages with `consumeMessagesDroppedAtLoad()` and deletes them.
    @ObservationIgnored private var messagesDroppedAtLoad: [BitchatMessage] = []
    /// Invoked on `@MainActor` when protected data becomes available after a
    /// locked-screen load/save failure and `loadAsync` succeeds.
    @ObservationIgnored var onProtectedDataRecovery: (@MainActor (Snapshot?, Bool) -> Void)?
    /// True from when a write or empty-history removal is submitted until the
    /// latest write generation succeeds, history is cleared or wiped, or
    /// persistence is disabled.
    @ObservationIgnored var needsWriteRetry = false
    /// Latest snapshot or empty-removal intent retained when no
    /// `onPendingWriteRetry` callback is installed (standalone callers).
    @ObservationIgnored var pendingWriteRetrySnapshot: Snapshot?
    /// Invoked on `@MainActor` when protected data becomes available while
    /// `needsWriteRetry` is true and readable history remains available.
    @ObservationIgnored var onPendingWriteRetry: (@MainActor () -> Void)?
    /// Lifecycle gate bumped on wipe/clear to cancel in-flight loads & writes.
    @ObservationIgnored let generationGate = GenerationGate()
    /// Load-only gate bumped when a synchronous flush supersedes an in-flight `loadAsync`.
    @ObservationIgnored private let loadGate = GenerationGate()
    /// Write-only coalescing gate bumped on each save so newer off-main
    /// encodes supersede stale queued writes without cancelling an active load.
    @ObservationIgnored let writeGate = GenerationGate()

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
        let fileStore = AppSupportFileStore(
            persistsToDisk: persistsToDisk,
            fileURL: fileURL,
            subdirectory: "history",
            fileName: "private-chats.sealed",
            protection: .untilFirstUserAuthentication,
            useDedicatedHistoryQueue: true
        )
        self.fileStore = fileStore
        self.sealedStore = SealedFileStore(
            fileStore: fileStore,
            keychainKey: Self.encryptionKeyName,
            aad: Self.sealingAAD,
            fallbackToEmptyAAD: true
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
    func hasActiveEphemeralChat(
        in conversations: ConversationStore,
        effectiveTimer: ((PeerID) -> DisappearingTimer)? = nil
    ) -> Bool {
        if hasPendingTimerLoad {
            return true
        }
        if let selected = conversations.selectedPrivatePeerID,
           (effectiveTimer?(selected) ?? timer(for: selected)) == .ephemeral {
            return true
        }
        for (id, conversation) in conversations.conversationsByID {
            guard !conversation.messages.isEmpty,
                  case .direct(let handle) = id else { continue }
            let peerID = handle.routingPeerID
            if (effectiveTimer?(peerID) ?? timer(for: peerID)) == .ephemeral {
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

        let key: SymmetricKey
        switch resolveExistingKey() {
        case .available(let existing):
            key = existing
        case .missing:
            discardHistoryWithLostKey()
            return nil
        case .unavailable:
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
        guard persistenceEnabledProvider(), let fileURL = fileStore.fileURL else {
            completion(nil, false)
            return
        }
        let generation = generationGate.current()
        let loadGeneration = loadGate.current()
        let gate = generationGate
        let existingCachedKey = cachedKey
        let keychainRef = keychain
        let sealed = sealedStore
        let customReadData = readData
        let testCacheDirectory = TestEnvironment.isRunningTests
            ? BlossomMediaCacheTestScope.directoryOverride
            : nil
        isLoadInFlight = true
        let handleReadResult: @Sendable (Result<Data?, Error>) -> Void = { [weak self] result in
            enum OffMainOutcome {
                case empty
                case loaded(Snapshot, [EncryptedRemoteMediaDescriptor], [BitchatMessage], SymmetricKey)
                case unavailable(Error)
                case keyUnavailable
                case keyLost
                case failed
            }

            let outcome: OffMainOutcome = {
                guard gate.matches(generation) else { return .empty }
                switch result {
                case .success(nil):
                    return .empty
                case .success(let sealedBytes?):
                    let key: SymmetricKey
                    if let existingCachedKey {
                        key = existingCachedKey
                    } else {
                        switch SealedFileStore.lookupExistingKey(in: keychainRef, key: Self.encryptionKeyName) {
                        case .available(let existing):
                            key = existing
                        case .missing:
                            return .keyLost
                        case .unavailable:
                            return .keyUnavailable
                        }
                    }
                    do {
                        let decoded = try sealed.openJSON(Snapshot.self, from: sealedBytes, using: key)
                            .movingLocationThreadsToGeohashKeys()
                        let (pruned, orphanedMedia, dropped) = Self.pruneSnapshotCollectingOrphanedMedia(decoded, now: now)
                        return .loaded(pruned, orphanedMedia, dropped, key)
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
                    if case .loaded(let pruned, _, _, _) = outcome {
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
                case .loaded(let pruned, let orphanedMedia, let dropped, let key):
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
                    self.rewriteFileAfterLoadDropped(dropped, keeping: pruned)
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
                case .keyLost:
                    self.discardHistoryWithLostKey()
                    self.isLoadInFlight = false
                    runWithTestCacheScope {
                        completion(nil, true)
                    }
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
        guard !isLoadInFlight else {
            onFinished?()
            return
        }
        guard loadUnavailable else {
            if needsWriteRetry {
                if !persistenceEnabledProvider() {
                    needsWriteRetry = false
                    pendingWriteRetrySnapshot = nil
                    clearDiskFileOnly()
                } else if let onPendingWriteRetry {
                    onPendingWriteRetry()
                } else if pendingWriteRetrySnapshot != nil {
                    retryPendingStandaloneSnapshot(now: now)
                }
            }
            onFinished?()
            return
        }
        guard persistenceEnabledProvider() else {
            loadUnavailable = false
            deferredSaveWhileUnavailable = false
            pendingUnavailableSnapshot = nil
            needsWriteRetry = false
            pendingWriteRetrySnapshot = nil
            clearDiskFileOnly()
            onFinished?()
            return
        }
        guard fileStore.fileURL != nil else {
            loadUnavailable = false
            deferredSaveWhileUnavailable = false
            pendingUnavailableSnapshot = nil
            needsWriteRetry = false
            pendingWriteRetrySnapshot = nil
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

    private func retryPendingStandaloneSnapshot(now: Date) {
        guard let pendingSnapshot = pendingWriteRetrySnapshot else { return }
        let pruned = pendingSnapshot.isEmpty
            ? pendingSnapshot
            : Self.prunedSnapshot(pendingSnapshot, now: now)
        persistSnapshot(pruned, synchronous: false)
    }

    /// Without its key the file can never be opened again, so keeping it would
    /// only block every later save. Files that fail to decrypt with a present
    /// key are kept.
    private func discardHistoryWithLostKey() {
        SecureLogger.warning("Private history key is gone; removing the unreadable file and starting clean", category: .security)
        clearDiskFileOnly()
        loadUnavailable = false
    }

    private func decodeAndPrune(sealedBytes: Data, key: SymmetricKey, now: Date) -> Snapshot? {
        do {
            let decoded = try sealedStore.openJSON(Snapshot.self, from: sealedBytes, using: key)
                .movingLocationThreadsToGeohashKeys()
            let (pruned, orphanedMedia, dropped) = Self.pruneSnapshotCollectingOrphanedMedia(decoded, now: now)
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
            rewriteFileAfterLoadDropped(dropped, keeping: pruned)
            return pruned
        } catch {
            loadUnavailable = true
            SecureLogger.error("Failed to decrypt or decode private history: \(error)", category: .security)
            return nil
        }
    }

    /// A load drops expired messages in memory only, so the file still holds
    /// them. Queues the rewrite at once instead of leaving it to a later save,
    /// which may never come if the app is not opened again. The queue is
    /// serial, so every later read and write of the file comes after it.
    private func rewriteFileAfterLoadDropped(_ dropped: [BitchatMessage], keeping pruned: Snapshot) {
        guard !dropped.isEmpty else { return }
        let localMediaPrefixes = [MimeType.Category.audio, .image, .file].map(\.messagePrefix)
        messagesDroppedAtLoad.append(contentsOf: dropped.filter { message in
            localMediaPrefixes.contains { message.content.hasPrefix($0) }
        })
        persistSnapshot(pruned, synchronous: false)
    }

    /// Returns and clears the messages that loads dropped as expired and whose
    /// local media files are still to be deleted.
    func consumeMessagesDroppedAtLoad() -> [BitchatMessage] {
        let dropped = messagesDroppedAtLoad
        messagesDroppedAtLoad = []
        return dropped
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
        effectiveTimer: ((PeerID) -> DisappearingTimer)? = nil,
        now: Date = Date(),
        synchronous: Bool = false
    ) {
        guard persistenceEnabledProvider() else {
            needsWriteRetry = false
            pendingWriteRetrySnapshot = nil
            clearDiskFileOnly()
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
                    effectiveTimer: effectiveTimer,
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
                        effectiveTimer: effectiveTimer,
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
                effectiveTimer: effectiveTimer,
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
            effectiveTimer: effectiveTimer,
            now: now
        )
        persistSnapshot(snapshot, synchronous: synchronous)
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
        needsWriteRetry = false
        pendingWriteRetrySnapshot = nil
        messagesDroppedAtLoad = []
        loadUnavailable = false
        cachedKey = nil
        deletedMessageIDs.removeAll()
        deletedMessageIDSet.removeAll()
        deletedThreadMessages.removeAll()
        deletedThreadMessageSet.removeAll()
        deletedBeforeByKey.removeAll()
        clearDiskFileOnly()
        _ = keychain.deleteIdentityKey(forKey: Self.encryptionKeyName)
    }

    /// Panic wipe: destroys disk file, Keychain encryption key, and timer state.
    func wipe() {
        generationGate.bump()
        loadGate.bump()
        isLoadInFlight = false
        deferredSaveDuringLoad = false
        deferredSaveWhileUnavailable = false
        pendingUnavailableSnapshot = nil
        needsWriteRetry = false
        pendingWriteRetrySnapshot = nil
        messagesDroppedAtLoad = []
        loadUnavailable = false
        cachedKey = nil
        timers.removeAll()
        activePositiveTimerCount = 0
        deletedMessageIDs.removeAll()
        deletedMessageIDSet.removeAll()
        deletedThreadMessages.removeAll()
        deletedThreadMessageSet.removeAll()
        deletedBeforeByKey.removeAll()
        fileStore.removeIgnoringErrors()
        _ = keychain.deleteIdentityKey(forKey: Self.encryptionKeyName)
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

}
