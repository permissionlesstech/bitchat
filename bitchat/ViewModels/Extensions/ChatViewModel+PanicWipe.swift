//
// ChatViewModel+PanicWipe.swift
// bitchat
//
// Activist-safety emergency panic wipe transaction: durably latches recovery,
// quiesces all transports and pipelines, wipes all keys/stores/caches/media,
// and only reopens services after the durable commit succeeds.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import Foundation
import SwiftUI
import Tor

struct PanicNetworkLifecycle: Sendable {
    let stop: @MainActor @Sendable () -> Void
    let restart: @MainActor @Sendable () -> Void

    static let noop = PanicNetworkLifecycle(stop: {}, restart: {})

    static var live: PanicNetworkLifecycle {
        PanicNetworkLifecycle(
            stop: {
                GeohashPresenceService.shared.stopForPanic()
                NetworkActivationService.shared.stopForPanic()
            },
            restart: {
                NetworkActivationService.shared.start()
                GeohashPresenceService.shared.start()
            }
        )
    }
}

/// Panic-wipe steps that keep pre-wipe alerts off the Lock Screen.
///
/// `fenceExtension` must run before `clear`. The Notification Service
/// Extension is a separate process: until its shared key is gone and its
/// generation has advanced, it can still post a decrypted banner after
/// Notification Center was emptied.
struct PanicNotificationOperations: Sendable {
    let fenceExtension: @MainActor @Sendable () -> Void
    let clear: @MainActor @Sendable () -> Void
    let syncPersistPrivateHistory: @MainActor @Sendable (Bool) -> Void

    init(
        fenceExtension: @escaping @MainActor @Sendable () -> Void,
        clear: @escaping @MainActor @Sendable () -> Void,
        syncPersistPrivateHistory: @escaping @MainActor @Sendable (Bool) -> Void = { persist in
            PushNotificationExtensionBridge.syncPersistPrivateHistory(persist)
        }
    ) {
        self.fenceExtension = fenceExtension
        self.clear = clear
        self.syncPersistPrivateHistory = syncPersistPrivateHistory
    }

    static var live: PanicNotificationOperations {
        PanicNotificationOperations(
            fenceExtension: { PushNotificationExtensionBridge.clearAll() },
            clear: { NotificationService.shared.clearAllNotificationsForPanic() },
            syncPersistPrivateHistory: { persist in
                PushNotificationExtensionBridge.syncPersistPrivateHistory(persist)
            }
        )
    }
}

extension ChatViewModel {

    // MARK: - Emergency Functions

    // PANIC: Emergency data clearing for activist safety
    @MainActor
    @discardableResult
    func panicClearAllData(restartServices: Bool = true) -> Bool {
        setPanicRecoveryBlocked(true)
        isPanicResetting = true
        defer { isPanicResetting = false }

        // Pre-sign push gateway revocation BEFORE tearing down networking or
        // erasing Keychain credentials, without blocking local wipe on network.
        let pushRevocation = PushWakeupService.shared.preparePanicRevocation()

        // Stop internet and location-presence work before clearing identity or
        // state. These services cancel their subscriptions and delayed tasks,
        // so old callbacks cannot reconnect during the transaction.
        panicNetworkLifecycle.stop()

        // Establish both independent durable intents before erasing anything.
        // `wipeMedia` will still attempt deletion if neither write succeeds.
        let recoveryIntent = panicRecoveryOperations.begin()

        // Quiesce the mesh before clearing stores. Identity replacement below
        // deliberately stays stopped until media deletion and marker commit.
        if let panicTransport = meshService as? PanicResettingTransport {
            panicTransport.suspendForPanicReset()
        } else {
            meshService.emergencyDisconnectAll()
        }

        // Invalidate detached media preparation, in-flight geohash PoW mining,
        // uncommitted public timeline batches, and close live capture file
        // handles before clearing state or removing the media directory.
        commandProcessor.resetForPanic()
        outgoingCoordinator.resetForPanic()
        publicMessagePipeline.reset()
        mediaTransferCoordinator.resetForPanic()
        liveVoiceCoordinator.resetForPanic()
        lifecycleCoordinator.resetForPanic()
        privateChatClearGeneration &+= 1
        uncommittedPrivateMediaDeletionIDs.removeAll(keepingCapacity: false)
        cachedMyFriendInvite = nil
        queuedPrivateChatClears.removeAll(keepingCapacity: false)
        privateChatClearInFlight = false

        // Fence the Notification Service Extension before emptying Notification
        // Center. Clearing the bridge deletes its shared key and advances its
        // generation, so a push decrypted from here on cannot commit or show a
        // preview. The full push wipe below clears the bridge again.
        panicNotificationOperations.fenceExtension()

        // Remove delivered and pending local notifications from Notification Center.
        panicNotificationOperations.clear()

        // Deny and release any clear-media confirmations before identities,
        // message state, and local files are wiped.
        cancelAllLegacyPrivateMediaConsents()

        // Clear all messages (public timelines and private chats live in the
        // single-writer ConversationStore; the derived `messages` view and
        // the legacy mirror empty with it)
        conversations.clearAll()
        clearTorTransientActivity()
        torBlocked = false
        NostrProtocol.clearCachedSharedKeys()
        InboxPinnedChats.clear()
        InboxMutedChats.clear()

        // Delete all keychain data (including Noise and Nostr keys)
        let keychainWipeCompleted = keychain.deleteAllKeychainData()
        if !keychainWipeCompleted {
            SecureLogger.error(
                "Panic keychain cleanup incomplete; recovery remains pending",
                category: .security
            )
        }

        // Clear UserDefaults identity data
        userDefaults.removeObject(forKey: "bitchat.noiseIdentityKey")
        userDefaults.removeObject(forKey: "bitchat.messageRetentionKey")
        userDefaults.removeObject(forKey: DMRelayListPublisher.digestKey)
        PostExpiry.clearPersisted(in: userDefaults)

        // Wipe persisted location state (selected channel, teleport set,
        // bookmarks). For an activist-safety wipe, where the user has been is
        // exactly the data an adversary inspecting the device wants. The app
        // runs on `LocationChannelManager.shared` (AppRuntime injects it), so
        // this wipes the process-wide state there; a test's own manager keeps
        // the wipe from resetting the channel under every other test.
        locationManager.panicWipe()

        // Reset nickname to anonymous
        nickname = "anon\(Int.random(in: 1000...9999))"
        userDefaults.set(nickname, forKey: nicknameKey)

        // Clear favorites and peer mappings
        // Clear through SecureIdentityStateManager instead of directly
        clearIdentityStore()
        peerIdentityStore.clearAll()
        unifiedPeerService.resetForPanic()
        allPeers = []
        peerIndex.removeAll(keepingCapacity: false)
        locationPresenceStore.reset()
        publicRateLimiter.reset()
        messageFormatter.resetForPanic()
        MessageRenderCache.shared.resetForPanic()
        lastGeoNotificationAt.removeAll(keepingCapacity: false)
        clearGeoDeliveryAcksForPanic()
        if !TestEnvironment.isRunningTests {
            ClipboardHelper.clearForPanic()
        }

        // Drop courier mail carried for third parties (memory and disk),
        // our own queued outbox, encrypted private history, the carried
        // public history, and the counters describing all of it
        historyPersistTask?.cancel()
        historyPersistTask = nil
        expirationSweepTask?.cancel()
        expirationSweepTask = nil
        encryptedHistoryStore.wipe()
        PrivacyModeSettings.resetForPanic(in: userDefaults)
        messageRouter.wipeOutbox()
        let gossipArchiveWipeCompleted = GossipMessageArchive.wipeDefault()
        if !gossipArchiveWipeCompleted {
            SecureLogger.error(
                "Panic gossip archive cleanup incomplete; recovery remains pending",
                category: .security
            )
        }

        // Ambient-liveliness bookkeeping and persisted preference resets
        userDefaults.removeObject(forKey: "chat.bitchat.storeAndForwardMetrics")
        ChatViewModelBootstrapper.deleteRetiredUserDefaults(from: userDefaults)
        MeshEchoSettings.reset(in: userDefaults)
        NotificationPrivacySettings.reset(in: userDefaults)
        // The spam filter keeps recent message text and sender keys for its repeat checks
        SpamFilterSettings.reset(in: userDefaults, filter: spamFilter)
        ComposerDraftStore.reset()
        // A hand-added relay names an operator someone chose to route through,
        // which is the kind of trace a wipe should not leave behind.
        NostrRelaySettings.reset(in: userDefaults)
        // Live voice streams before release and plays strangers out loud, so a
        // wiped device comes back with it off, like a fresh install.
        PTTSettings.reset(in: userDefaults)
        LocationNotesDependencies.clearCachedIdentitiesForPanic()
        CashuTokenDecoder.resetForPanic()
        LocationStateManager.shared.setCrewCoordinateCaptureEnabled(false)
        PublicChatModel.clearPersistedLastViewedMeshTimestamp(in: userDefaults)
        Color.clearPeerColorCache()

        // Drain all registered singleton caches, persistent stores, and runtime
        // services deterministically by phase (.caches -> .persistentStores -> .runtimeState).
        // Note: PushWakeupService.shared.preparePanicRevocation() already ran above
        // before Keychain wipe; the pre-signed revocation request is dispatched after
        // `panicNetworkLifecycle.restart()` below.
        let registryWipeCompleted = PanicWipeRegistry.shared.wipeAll()

        // Drop private group outbox, keys, and rosters (keychain + disk)
        groupCoordinator.resetForPanic()
        groupStore.wipe()
        nostrPeerRouteStore.wipe()
        privateConversationCoordinator.resetForPanic()
        messageRouter.nostrTransport?.updateAdditionalNostrRoutes([:])

        // Drop any share-extension handoff staged in the app group. The normal
        // panic path clears this through AppChromeModel.onPanicWipe, but the
        // crash-recovery replay calls this method directly and would otherwise
        // let a staged envelope survive the wipe. Clearing here is idempotent
        // (it only removes the app-group key), so the double-clear is harmless.
        if let sharedDefaults = BitchatApp.sharedUserDefaults() {
            SharedContentStore(defaults: sharedDefaults).discardAll()
        }

        // Clear instance-scoped verification coordinator state.
        verificationCoordinator.resetForPanic()

        // Clear autocomplete state
        autocompleteSuggestions.removeAll()
        showAutocomplete = false
        autocompleteRange = nil
        selectedAutocompleteIndex = 0

        // Clear selected private chat
        selectedPrivateChatPeer = nil

        // Clear live location/geohash session state. Persisted location state
        // was wiped above, but the running view model can still be scoped to a
        // geohash channel and hold subscriptions tied to the old Nostr identity.
        activeChannel = .mesh
        setGeoChatSubscriptionID(nil)
        setGeoDmSubscriptionID(nil)
        _ = clearGeoSamplingSubs()
        cachedGeohashIdentity = nil
        clearNostrKeyMappingsForPanic()
        // Every pubkey seen in any geohash this session, with when.
        participantTracker.clear()

        // Clear read receipt tracking
        clearReadReceiptsForPanic()
        flushPersistedReadReceiptsSynchronously()
        let processedEventWipeCompleted = deduplicationService.clearAll()

        // IMPORTANT: Clear Nostr-related state
        // Drop relay subscriptions, handlers, pending sends, paced ACKs, and
        // replay state. Geohash DM handlers and paced ACK closures can capture
        // pre-wipe Nostr identities, so a plain disconnect is not enough here.
        NostrTransport.sharedAckPacer.resetForPanic()
        NostrRelayManager.shared.resetForPanicWipe()
        // Clearing relay handlers stops NEW events, but a detached gift-wrap
        // decrypt spawned just before the wipe still holds a pre-wipe key and
        // ciphertext; bump the pipeline's wipe generation so its result is
        // dropped at the main-actor delivery hop instead of landing here.
        nostrCoordinator.subscriptions.resetForPanic()
        nostrCoordinator.inbound.invalidateInFlightDecrypts()
        nostrRelayManager = nil
        geohashNostrTransportStorage = nil

        // Clear Nostr identity associations
        idBridge.clearAllAssociations()

        // Wipe Arti Tor state on disk (keep unit tests away from the host
        // user's Application Support tree). `GeoRelayDirectory.shared` is
        // already drained above via `PanicWipeRegistry.shared.wipeAll()`.
        var torStateWipeCompleted = true
        if !TestEnvironment.isRunningTests {
            torStateWipeCompleted = TorManager.shared.wipeStateDirectoryForPanic()
        }

        // Replace the BLE identity while keeping the radio stopped. It may
        // reopen only after the durable panic transaction commits.
        if let panicTransport = meshService as? PanicResettingTransport {
            panicTransport.resetIdentityForPanic(
                currentNickname: nickname,
                restartServices: false
            )
        } else {
            meshService.setNickname(nickname)
        }

        // Wipe OS-managed transient caches (tmp media/PushToTalk copies,
        // notification attachments, HTTP storages, WebKit website data) BEFORE
        // committing the durable panic transaction so an error or crash retains
        // recovery markers and retries deletion on next launch.
        let transientContainersWipeCompleted = panicRecoveryOperations.wipeTransientContainers()
        if !transientContainersWipeCompleted {
            SecureLogger.error(
                "Panic transient container cleanup incomplete; recovery remains pending",
                category: .security
            )
        }

        // The wipe must finish before this security action returns. A detached
        // task could otherwise lose a race with a new capture or app exit and
        // leave pre-panic media behind.
        let panicCompleted: Bool
        do {
            try panicRecoveryOperations.wipeMedia(recoveryIntent)
            if keychainWipeCompleted
                && torStateWipeCompleted
                && gossipArchiveWipeCompleted
                && registryWipeCompleted
                && transientContainersWipeCompleted
                && processedEventWipeCompleted {
                try panicRecoveryOperations.complete()
                panicCompleted = true
                SecureLogger.info(
                    "🗑️ Deleted all media files during panic clear",
                    category: .session
                )
            } else {
                // Do not clear either durable recovery marker. Startup must
                // retry the entire transaction before any transport restarts.
                panicCompleted = false
            }
        } catch {
            panicCompleted = false
            SecureLogger.error(
                "Panic transaction did not commit; services remain stopped: \(error)",
                category: .security
            )
        }
        setPanicRecoveryBlocked(!panicCompleted)

        // Sweep Notification Center once more. An extension run that committed
        // just before the fence can deliver its banner after the first sweep.
        panicNotificationOperations.clear()

        // BCH-01-013: Clear iOS app switcher snapshots. Keep tests away from
        // the host user's real cache tree just as the default media wipe does.
        #if os(iOS)
        if !TestEnvironment.isRunningTests {
            Self.clearAppSwitcherSnapshots()
        }
        #endif

        // Clear in-memory debug log ring buffer so pre-panic entries do not survive wipe.
        SecureLogger.clearBuffer()

        guard panicCompleted else {
            PushWakeupService.shared.dispatchPanicRevocation(pushRevocation)
            return false
        }

        if let panicTransport = meshService as? PanicResettingTransport {
            // Startup recovery reopens admission but leaves actual service
            // start to the bootstrapper immediately after this method.
            panicTransport.completePanicReset(
                restartServices: restartServices
            )
        }

        if restartServices {
            // All persistent state and media are gone. Bring each service back
            // only now, under the new identity — a panic-resetting transport
            // owns its own restart sequencing above.
            if !(meshService is PanicResettingTransport) {
                meshService.startServices()
            }

            if !TestEnvironment.isRunningTests {
                nostrRelayManager = NostrRelayManager.shared
                setupNostrMessageHandling()
            }
            panicNetworkLifecycle.restart()
        }

        // Dispatch best-effort pre-signed push gateway revocation now that any
        // restarted Tor runtime is starting with a wiped state directory.
        PushWakeupService.shared.dispatchPanicRevocation(pushRevocation)

        // In a duress scenario "did it work?" must not be a guess — the
        // natural response to uncertainty is to trigger the wipe again.
        // The failure case surfaces separately via `panicRecoveryBlocked`.
        addMeshOnlySystemMessage(
            String(localized: "system.panic.completed", defaultValue: "all data wiped — new identity created", comment: "System message confirming a successful panic wipe")
        )

        return true
    }

    /// Re-evaluates panic-recovery state after an indeterminate startup check
    /// (when storage was unreadable at launch). Never initiates a destructive
    /// wipe without an affirmative `true` from `panicRecoveryOperations.isPending()`.
    /// Returns `true` when services are unblocked (either no wipe was pending
    /// or a confirmed pending wipe completed cleanly). `beforeWipe` runs only
    /// when a wipe is pending.
    @MainActor
    @discardableResult
    func retryPanicRecoveryCheck(
        restartServices: Bool = true,
        beforeWipe: @MainActor () -> Void = {}
    ) -> Bool {
        let isPending: Bool
        do {
            isPending = try panicRecoveryOperations.isPending()
        } catch {
            setPanicRecoveryBlocked(true, indeterminate: true)
            SecureLogger.error(
                "Panic-recovery recheck still indeterminate; keeping services suspended: \(error)",
                category: .security
            )
            return false
        }

        // A blocked launch skipped its own startup. Run that instead of a restart.
        let restartNow = restartServices && hasCompletedRuntimeStartup
        if isPending {
            beforeWipe()
            guard panicClearAllData(restartServices: restartNow) else { return false }
        } else {
            setPanicRecoveryBlocked(false)
            if let panicTransport = meshService as? PanicResettingTransport {
                panicTransport.completePanicReset(restartServices: restartNow)
            } else if restartNow {
                meshService.startServices()
            }
        }
        if restartServices {
            completeRuntimeStartupIfNeeded()
        }
        return true
    }

    /// BCH-01-013: Clear iOS app switcher snapshots during panic mode
    /// iOS stores preview screenshots in Library/SplashBoard/Snapshots/
    /// (and historically Library/Caches/Snapshots/<bundle_id>/).
    /// These could reveal sensitive information visible in the app at the time.
    #if os(iOS)
    private nonisolated static func clearAppSwitcherSnapshots() {
        PrivacyScreen.clearCachedSnapshots()
    }
    #endif

    /// True when the process runs inside a private per-app container (always on
    /// iOS; on macOS only when App Sandbox is active). Prevents unsandboxed
    /// macOS development builds from deleting shared user directories under
    /// `~/Library` or `$TMPDIR`.
    nonisolated static var hasPrivateAppContainer: Bool {
        #if os(iOS)
        return true
        #else
        return ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
        #endif
    }

    /// Clears transient OS- and framework-managed files during panic wipe:
    /// `tmp/` (e.g. PushToTalk avatar JPEGs, picker/export copies),
    /// `Library/Caches/Attachments`, `Library/HTTPStorages/<bundleID>`,
    /// `Library/WebKit/WebsiteData`, `Library/Caches/WebKit`, and shared
    /// `URLCache`/cookie storage.
    @discardableResult
    nonisolated static func clearTransientContainersForPanic(
        temporaryDirectory: URL? = nil,
        libraryDirectory: URL? = nil,
        bundleID: String = BitchatApp.bundleID,
        hasPrivateContainer: Bool = hasPrivateAppContainer,
        fileManager: FileManager = .default
    ) -> Bool {
        if temporaryDirectory == nil && libraryDirectory == nil {
            URLCache.shared.removeAllCachedResponses()
            HTTPCookieStorage.shared.removeCookies(since: .distantPast)
        }

        var allSucceeded = true
        let allowUnscopedTempCleanup = temporaryDirectory != nil || hasPrivateContainer
        let tempDir = temporaryDirectory ?? fileManager.temporaryDirectory
        if allowUnscopedTempCleanup && fileManager.fileExists(atPath: tempDir.path) {
            do {
                let items = try fileManager.contentsOfDirectory(
                    at: tempDir,
                    includingPropertiesForKeys: nil
                )
                for item in items {
                    do {
                        try fileManager.removeItem(at: item)
                    } catch where Self.isMissingFileError(error) {
                        continue
                    } catch {
                        allSucceeded = false
                        SecureLogger.warning(
                            "Failed to remove temporary item during panic wipe (\(item.lastPathComponent)): \(error)",
                            category: .session
                        )
                    }
                }
            } catch {
                allSucceeded = false
                SecureLogger.warning(
                    "Failed to list temporary directory during panic wipe: \(error)",
                    category: .session
                )
            }
        }

        let resolvedLibraryDir: URL?
        if let libraryDirectory {
            resolvedLibraryDir = libraryDirectory
        } else {
            resolvedLibraryDir = try? fileManager.url(
                for: .libraryDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: false
            )
        }

        if let resolvedLibraryDir {
            var transientDirs = [
                resolvedLibraryDir.appendingPathComponent("HTTPStorages/\(bundleID)", isDirectory: true)
            ]
            if libraryDirectory != nil || hasPrivateContainer {
                transientDirs.append(contentsOf: [
                    resolvedLibraryDir.appendingPathComponent("Caches/Attachments", isDirectory: true),
                    resolvedLibraryDir.appendingPathComponent("WebKit/WebsiteData", isDirectory: true),
                    resolvedLibraryDir.appendingPathComponent("Caches/WebKit", isDirectory: true)
                ])
            }
            for dir in transientDirs where fileManager.fileExists(atPath: dir.path) {
                do {
                    try fileManager.removeItem(at: dir)
                } catch where Self.isMissingFileError(error) {
                    continue
                } catch {
                    allSucceeded = false
                    SecureLogger.warning(
                        "Failed to remove transient container during panic wipe (\(dir.lastPathComponent)): \(error)",
                        category: .session
                    )
                }
            }
        }

        return allSucceeded
    }

    private nonisolated static func isMissingFileError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileNoSuchFileError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(POSIXErrorCode.ENOENT.rawValue) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isMissingFileError(underlying)
        }
        return false
    }

    /// Removes orphaned regular files in `tmp/` older than `maxAge` (default 24h),
    /// such as leaked PushToTalk avatar JPEGs and picker/export copies, without
    /// touching recently created files or framework subdirectories.
    @discardableResult
    nonisolated static func sweepStaleTemporaryFiles(
        in temporaryDirectory: URL? = nil,
        maxAge: TimeInterval = 24 * 3600,
        now: Date = Date(),
        hasPrivateContainer: Bool = hasPrivateAppContainer,
        fileManager: FileManager = .default
    ) -> Int {
        guard temporaryDirectory != nil || hasPrivateContainer else {
            return 0
        }
        let tempDir = temporaryDirectory ?? fileManager.temporaryDirectory
        guard let items = try? fileManager.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsSubdirectoryDescendants]
        ) else {
            return 0
        }
        let cutoff = now.addingTimeInterval(-max(0, maxAge))
        var removedCount = 0
        for item in items {
            guard let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate,
                  modified < cutoff else {
                continue
            }
            if (try? fileManager.removeItem(at: item)) != nil {
                removedCount += 1
            }
        }
        if removedCount > 0 {
            SecureLogger.info("🧹 Swept \(removedCount) stale temporary file(s) from tmp/", category: .session)
        }
        return removedCount
    }

    // MARK: - Identity Replacement Cleanup

    /// Fences the Notification Service Extension and clears pre-restore local UI
    /// drafts, buffered public message batches, staged share-extension handoffs,
    /// and in-flight history timers before the restored identity re-syncs its own
    /// extension bridge payload. The caller clears Notification Center and the
    /// inbox pins and mutes after this returns.
    @MainActor
    func resetLocalUIAndPushExtensionForIdentityChange(notificationCenter: NotificationCenter = .default) {
        let shouldPersistHistory = PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults)
        panicNotificationOperations.fenceExtension()
        panicNotificationOperations.syncPersistPrivateHistory(shouldPersistHistory)

        cancelPendingHistoryAndExpirationTasks()
        publicMessagePipeline.reset()
        lifecycleCoordinator.resetForPanic()
        ComposerDraftStore.reset()
        notificationCenter.post(
            name: ComposerDraftModel.resetForIdentityChangeNotification,
            object: self
        )

        autocompleteSuggestions.removeAll()
        showAutocomplete = false
        autocompleteRange = nil
        selectedAutocompleteIndex = 0

        notificationCenter.post(
            name: SharedContentImportModel.resetForIdentityChangeNotification,
            object: self,
            userInfo: [SharedContentImportModel.ephemeralPrivacyModeUserInfoKey: !shouldPersistHistory]
        )
        if !TestEnvironment.isRunningTests, let sharedDefaults = BitchatApp.sharedUserDefaults() {
            let sharedStore = SharedContentStore(defaults: sharedDefaults)
            sharedStore.discardAll()
            sharedStore.setEphemeralPrivacyMode(!shouldPersistHistory)
        }
    }

    @MainActor
    func cancelPendingHistoryAndExpirationTasks() {
        historyPersistTask?.cancel()
        historyPersistTask = nil
        expirationSweepTask?.cancel()
        expirationSweepTask = nil
    }
}
