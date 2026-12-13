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
        identityManager.clearAllIdentityData()
        peerIdentityStore.clearAll()
        unifiedPeerService.resetForPanic()
        allPeers = []
        peerIndex.removeAll(keepingCapacity: false)
        locationPresenceStore.reset()
        publicRateLimiter.reset()
        TransferProgressManager.shared.resetForPanic()
        messageFormatter.resetForPanic()
        lastGeoNotificationAt.removeAll(keepingCapacity: false)
        clearGeoDeliveryAcksForPanic()
        if !TestEnvironment.isRunningTests {
            ClipboardHelper.clearForPanic()
        }

        // Clear persistent favorites from keychain
        FavoritesPersistenceService.shared.clearAllFavorites()

        // Drop courier mail carried for third parties (memory and disk),
        // our own queued outbox, encrypted private history, the carried
        // public history, and the counters describing all of it
        historyPersistTask?.cancel()
        historyPersistTask = nil
        expirationSweepTask?.cancel()
        expirationSweepTask = nil
        encryptedHistoryStore.wipe()
        PrivacyModeSettings.resetForPanic(in: userDefaults)
        CourierStore.shared.wipe()
        BridgeCourierService.shared.wipe()
        BridgeService.shared.resetForPanic()
        GatewayService.shared.resetForPanic()
        messageRouter.wipeOutbox()
        GossipMessageArchive.wipeDefault()

        // Ambient-liveliness bookkeeping: sampled nearby-chat previews and
        // legacy persisted activity keys
        GeohashChatActivityTracker.shared.clear()
        UserDefaults.standard.removeObject(forKey: "chat.bitchat.storeAndForwardMetrics")
        ChatViewModelBootstrapper.deleteRetiredUserDefaults(from: .standard)
        MeshEchoSettings.reset()
        NotificationPrivacySettings.reset()
        // The spam filter keeps recent message text and sender keys for its repeat checks
        SpamFilterSettings.reset(filter: spamFilter)
        ComposerDraftStore.reset()
        // A hand-added relay names an operator someone chose to route through,
        // which is the kind of trace a wipe should not leave behind.
        NostrRelaySettings.reset()
        // Live voice streams before release and plays strangers out loud, so a
        // wiped device comes back with it off, like a fresh install.
        PTTSettings.reset()
        HomeFeedManager.shared.resetForPanic()
        LocationNotesPool.shared.resetForPanic()
        LocationNotesDependencies.clearCachedIdentitiesForPanic()
        NostrFollowsStore.shared.resetForPanic()
        NostrProfileStore.shared.resetForPanic()
        BlossomMediaService.shared.resetForPanic()
        WaveformCache.shared.resetForPanic()
        VoiceNotePlaybackCoordinator.shared.stopAllForPanic()
        LocalWebOfTrustService.shared.resetForPanic()
        ImageDownsampler.resetForPanic()
        CashuTokenDecoder.resetForPanic()
        CashuMintClient.shared.resetForPanic()
        CashuWalletStore.shared.wipe()
        NostrPeerInteropStore.shared.resetForPanic()
        CrewRadarStore.shared.wipe()
        TriBandRadioCoordinator.shared.resetForPanic()
        LocationStateManager.shared.setCrewCoordinateCaptureEnabled(false)
        DeviceLinkingService.shared.resetForPanic()
        // Wipe all local push state & OS APNs registration synchronously now;
        // the pre-signed revocation request is dispatched after `panicNetworkLifecycle.restart()`
        // below so a freshly restarted Tor instance can transmit it fail-closed.
        PushWakeupService.shared.wipeLocalStateForPanic()
        PublicChatModel.clearPersistedLastViewedMeshTimestamp()
        Color.clearPeerColorCache()

        // Drop private group outbox, keys, and rosters (keychain + disk)
        groupCoordinator.resetForPanic()
        groupStore.wipe()
        nostrPeerRouteStore.wipe()
        privateConversationCoordinator.resetForPanic()
        messageRouter.nostrTransport?.updateAdditionalNostrRoutes([:])
        // Drop cached peers' prekey bundles (who we could write to is
        // metadata too). Our own prekey privates are keychain-backed and go
        // with deleteAllKeychainData above plus the identity reset below.
        PrekeyBundleStore.shared.wipe()
        // Drop bulletin-board posts and tombstones (memory and disk); board
        // posts are signed with our identity key and persist for days.
        BoardStore.shared.wipe()

        // Drop any share-extension handoff staged in the app group. The normal
        // panic path clears this through AppChromeModel.onPanicWipe, but the
        // crash-recovery replay calls this method directly and would otherwise
        // let a staged envelope survive the wipe. Clearing here is idempotent
        // (it only removes the app-group key), so the double-clear is harmless.
        if let sharedDefaults = BitchatApp.sharedUserDefaults() {
            SharedContentStore(defaults: sharedDefaults).discardAll()
        }

        // Clear cached QR verification payload and pending verification state.
        VerificationService.shared.resetForPanic()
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
        deduplicationService.clearAll()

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

        // Wipe cached geo relay list and Arti Tor state on disk (keep unit
        // tests away from the host user's Application Support tree).
        var torStateWipeCompleted = true
        if !TestEnvironment.isRunningTests {
            GeoRelayDirectory.shared.resetForPanic()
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

        // The wipe must finish before this security action returns. A detached
        // task could otherwise lose a race with a new capture or app exit and
        // leave pre-panic media behind.
        let panicCompleted: Bool
        do {
            try panicRecoveryOperations.wipeMedia(recoveryIntent)
            if keychainWipeCompleted && torStateWipeCompleted {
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

    /// BCH-01-013: Clear iOS app switcher snapshots during panic mode
    /// iOS stores preview screenshots in Library/SplashBoard/Snapshots/
    /// (and historically Library/Caches/Snapshots/<bundle_id>/).
    /// These could reveal sensitive information visible in the app at the time.
    #if os(iOS)
    private nonisolated static func clearAppSwitcherSnapshots() {
        PrivacyScreen.clearCachedSnapshots()
    }
    #endif

    // MARK: - Identity Replacement Cleanup

    /// Clears pre-restore local UI drafts, inbox pin/mute preferences, buffered
    /// public message batches, staged share-extension handoffs, in-flight history
    /// timers, and Notification Service Extension / Notification Center state
    /// before the restored identity re-syncs its own extension bridge payload.
    @MainActor
    func resetLocalUIAndNotificationsForIdentityChange(notificationCenter: NotificationCenter = .default) {
        let shouldPersistHistory = PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults)
        panicNotificationOperations.fenceExtension()
        panicNotificationOperations.syncPersistPrivateHistory(shouldPersistHistory)
        panicNotificationOperations.clear()

        cancelPendingHistoryAndExpirationTasks()
        publicMessagePipeline.reset()
        lifecycleCoordinator.resetForPanic()
        ComposerDraftStore.reset()
        notificationCenter.post(
            name: ComposerDraftModel.resetForIdentityChangeNotification,
            object: self
        )
        InboxPinnedChats.clear(in: userDefaults)
        InboxMutedChats.clear(in: userDefaults)
        if !TestEnvironment.isRunningTests, userDefaults !== UserDefaults.standard {
            InboxPinnedChats.clear()
            InboxMutedChats.clear()
        }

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
