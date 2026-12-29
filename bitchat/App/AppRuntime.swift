import BitFoundation
import BitLogger
import Combine
import Foundation
import Observation
import SwiftUI
import Tor
import UserNotifications
#if os(iOS)
import BackgroundTasks
import Synchronization
import UIKit
#elseif os(macOS)
import AppKit
#endif

@Observable
@MainActor
final class AppRuntime {
    let chatViewModel: ChatViewModel
    /// Single source of truth for conversation message state and selection
    /// (docs/CONVERSATION-STORE-DESIGN.md). Owned here; the feature models
    /// and `ChatViewModel` observe and mutate it through its intent API.
    let conversations: ConversationStore
    let publicChatModel: PublicChatModel
    let privateInboxModel: PrivateInboxModel
    let privateConversationModel: PrivateConversationModel
    let verificationModel: VerificationModel
    let conversationUIModel: ConversationUIModel
    let composerAutocompleteModel: ComposerAutocompleteModel
    let locationChannelsModel: LocationChannelsModel
    let peerListModel: PeerListModel
    let appChromeModel: AppChromeModel
    let boardAlertsModel: BoardAlertsModel
    let environmentModels: AppEnvironmentModels

    private let routes: AppRouteCoordinator
    private let dependencies: AppRuntimeDependencies
    private let userDefaults: UserDefaults
    private var cancellables = Set<AnyCancellable>()
    private var started = false
    private var lastNostrRelayConnectedState = false

    private(set) var didEnterBackground = false
    private var isTemporarilyInactiveFromForeground = false
    private var backgroundWakeLifecycleGeneration: UInt64 = 0
    private var hasDeferredBackgroundGeoWork = false
    private var backgroundWakeLeaseCount = 0
    private var backgroundWakeOwnsTorForeground = false
    private var hasRebuiltTorSessionForBackgroundWake = false
    /// A live crew share keeps relays and Tor connected in the background, so
    /// that members out of Bluetooth range still get our pins.
    private var holdsNetworkForCrewShare = false
    #if os(iOS)
    let crewShareActivity = CrewShareActivityController()
    #endif
    private var foregroundTorReconnectTask: Task<Void, Never>?
    private var foregroundTorReconnectGeneration: UInt64 = 0

    private func cancelForegroundTorReconnectTask() {
        foregroundTorReconnectGeneration &+= 1
        foregroundTorReconnectTask?.cancel()
        foregroundTorReconnectTask = nil
    }

    init(
        keychain: KeychainManagerProtocol = KeychainManager.makeDefault(),
        idBridge: NostrIdentityBridge = .shared,
        sharedContentStore: SharedContentStore? = nil,
        dependencies: AppRuntimeDependencies? = nil,
        transport: Transport? = nil,
        nostrTransport: NostrTransport? = nil,
        userDefaults: UserDefaults = .standard,
        viewServices: AppViewServices? = nil
    ) {
        if !TestEnvironment.isRunningTests {
            PrivacyModeSettings.migrateLegacyInstallIfNeeded()
            if PrivacyModeSettings.currentMode(in: userDefaults) == .stealth {
                NotificationService.shared.clearNearbyNotificationsForStealth()
            }
            ChatViewModelBootstrapper.deleteRetiredUserDefaults(from: .standard)
        }
        if !PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults) {
            if Self.shouldManageEncryptedMediaCacheForCurrentRuntime() {
                BlossomMediaService.clearEncryptedRemoteMediaCache()
            }
            BLEIncomingFileStore.activeForLifecycle?.clearAllMedia()
        }
        let dependencies = dependencies ?? .live()
        self.dependencies = dependencies
        self.userDefaults = userDefaults
        let conversations = ConversationStore()
        let peerIdentityStore = PeerIdentityStore()
        let locationPresenceStore = LocationPresenceStore()
        let locationManager = dependencies.locationManager()
        let identityManager = SecureIdentityStateManager(keychain)
        self.conversations = conversations
        if let transport {
            self.chatViewModel = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                transport: transport,
                conversations: conversations,
                peerIdentityStore: peerIdentityStore,
                locationPresenceStore: locationPresenceStore,
                locationManager: locationManager,
                userDefaults: userDefaults,
                readReceiptsDefaults: userDefaults,
                nostrTransport: nostrTransport,
                nostrActivationAllowed: dependencies.activationAllowed,
                panicRecoveryOperations: .ephemeral(),
                panicNetworkLifecycle: .noop
            )
        } else {
            self.chatViewModel = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                conversations: conversations,
                peerIdentityStore: peerIdentityStore,
                locationPresenceStore: locationPresenceStore,
                locationManager: locationManager,
                userDefaults: userDefaults,
                readReceiptsDefaults: userDefaults,
                nostrTransport: nostrTransport,
                nostrActivationAllowed: dependencies.activationAllowed
            )
        }
        if dependencies.isApplicationBackgrounded() {
            // Seed background posture immediately on cold background launches so
            // pre-SwiftUI silent pushes / BGAppRefreshTasks keep notifications
            // enabled and mark background exit for the next foreground transition.
            self.chatViewModel.setAppActive(false)
            dependencies.setTorAppForeground(false)
            self.didEnterBackground = true
            self.isTemporarilyInactiveFromForeground = false
        }
        let chatVMForPush = self.chatViewModel
        dependencies.configurePushEphemeralPeerIDsProvider? { [weak chatVMForPush] in
            guard let timers = chatVMForPush?.encryptedHistoryStore.timers else { return [] }
            var result = Set<PeerID>()
            for (peerID, timer) in timers where timer == .ephemeral {
                result.insert(peerID)
            }
            return result
        }
        dependencies.configurePushExtensionSyncProviders(
            { identityManager.getBlockedNostrPubkeys() },
            { identityManager.isBlocked(fingerprint: $0) },
            { [weak chatVMForPush] in chatVMForPush?.nostrKeyMapping ?? [:] },
            { [weak chatVMForPush] peerID in
                chatVMForPush?.encryptedHistoryStore.timer(for: peerID) == .ephemeral
            }
        )
        let chatVMForPublicModel = self.chatViewModel
        self.publicChatModel = PublicChatModel(
            conversations: conversations,
            myPeerIDProvider: { [weak chatVMForPublicModel] in
                chatVMForPublicModel?.meshService.myPeerID
            }
        )
        let resolvedViewServices = viewServices ?? AppViewServices(
            locationStateManager: locationManager,
            nostrIdentityBridge: idBridge
        )
        self.privateInboxModel = PrivateInboxModel(conversations: conversations)
        self.locationChannelsModel = LocationChannelsModel(
            manager: locationManager,
            network: resolvedViewServices.networkActivationService
        )
        self.privateConversationModel = PrivateConversationModel(
            chatViewModel: self.chatViewModel,
            conversations: conversations,
            locationChannelsModel: self.locationChannelsModel,
            peerIdentityStore: peerIdentityStore,
            hasLinkedDevicesProvider: dependencies.hasLinkedDevices
        )
        self.verificationModel = VerificationModel(
            chatViewModel: self.chatViewModel,
            privateConversationModel: self.privateConversationModel,
            peerIdentityStore: peerIdentityStore
        )
        self.conversationUIModel = ConversationUIModel(
            chatViewModel: self.chatViewModel,
            privateConversationModel: self.privateConversationModel,
            conversations: conversations
        )
        self.composerAutocompleteModel = ComposerAutocompleteModel(chatViewModel: self.chatViewModel)
        self.peerListModel = PeerListModel(
            chatViewModel: self.chatViewModel,
            conversations: conversations,
            locationChannelsModel: self.locationChannelsModel,
            peerIdentityStore: peerIdentityStore,
            locationPresenceStore: locationPresenceStore
        )
        let resolvedSharedContentStore: SharedContentStore?
        if let sharedContentStore {
            resolvedSharedContentStore = sharedContentStore
        } else if let sharedDefaults = BitchatApp.sharedUserDefaults() {
            resolvedSharedContentStore = SharedContentStore(defaults: sharedDefaults)
        } else {
            resolvedSharedContentStore = nil
        }
        let sharedContentImportModel = SharedContentImportModel(store: resolvedSharedContentStore)
        var cancelPendingHandoffDrain: (@MainActor () -> Void)?
        self.appChromeModel = AppChromeModel(
            chatViewModel: self.chatViewModel,
            privateInboxModel: self.privateInboxModel,
            onPanicWipe: {
                cancelPendingHandoffDrain?()
                sharedContentImportModel.discardAll()
            }
        )
        let chatViewModel = self.chatViewModel
        self.boardAlertsModel = BoardAlertsModel(
            arrivals: dependencies.boardArrivals(),
            wipes: dependencies.boardWipes(),
            dependencies: BoardAlertsModel.Dependencies(
                isOwnPost: { post in
                    let key = chatViewModel.meshService.noiseSigningPublicKeyData()
                    return !key.isEmpty && key == post.authorSigningKey
                },
                emitSystemLine: { content, geohash in
                    if geohash.isEmpty {
                        chatViewModel.addMeshOnlySystemMessage(content)
                    } else {
                        chatViewModel.addGeohashSystemMessage(content, geohash: geohash)
                    }
                }
            )
        )
        self.environmentModels = AppEnvironmentModels(
            publicChatModel: publicChatModel,
            privateInboxModel: privateInboxModel,
            privateConversationModel: privateConversationModel,
            verificationModel: verificationModel,
            conversationUIModel: conversationUIModel,
            composerAutocompleteModel: composerAutocompleteModel,
            locationChannelsModel: locationChannelsModel,
            peerListModel: peerListModel,
            appChromeModel: appChromeModel,
            boardAlertsModel: boardAlertsModel,
            sharedContentImportModel: sharedContentImportModel,
            viewServices: resolvedViewServices
        )
        if !dependencies.isApplicationBackgrounded() && chatViewModel.networkActivationAllowed {
            dependencies.prefetchGeoRelays()
        }
        self.routes = AppRouteCoordinator(
            chatViewModel: chatViewModel,
            models: environmentModels,
            dependencies: .init(
                clearDeliveredNotifications: dependencies.clearDeliveredNotifications,
                clearDeliveredNotificationIDs: dependencies.clearDeliveredNotificationIDs,
                consumePushAuthenticatedHandoff: dependencies.consumePushAuthenticatedHandoff,
                drainPushAuthenticatedHandoffs: dependencies.drainPushAuthenticatedHandoffs,
                addCrewInviteFavorite: dependencies.addCrewInviteFavorite,
                pushHandoffStoreWaitTimeout: dependencies.pushHandoffStoreWaitTimeout
            )
        )
        appChromeModel.acceptCrewInvite = { [weak routes = self.routes] crewInvite in
            routes?.acceptCrewInvite(crewInvite)
        }
        cancelPendingHandoffDrain = { [weak routes = self.routes] in
            routes?.cancelPendingHandoffDrain()
        }
        bindRuntimeObservers()
        startCrewLocationSharer()
        dependencies.attachNotificationDelegate(self)
        dependencies.registerNotificationCategories()
    }

    private func startCrewLocationSharer() {
        let groups = chatViewModel
        crewLocationSharer.start(
            send: { [weak groups] beacon, groupID, viaRelays in
                guard let groups, let group = groups.groupStore.group(withID: groupID) else {
                    return CrewPinDispatch()
                }
                return groups.groupCoordinator.sendCrewLocationBeacon(
                    beacon, to: group.peerID, viaRelays: viaRelays
                )
            },
            onChange: { [weak self] shares, health in
                self?.crewSharesDidChange(shares, health: health)
            }
        )
        #if os(iOS)
        let radarStore = environmentModels.viewServices.crewRadarStore
        crewShareActivity.start { [weak radarStore] in radarStore?.stopAllSharing() }
        #endif
    }

    private var crewLocationSharer: CrewLocationSharer {
        environmentModels.viewServices.crewLocationSharer
    }

    private func showCrewShareActivity(_ shares: [Data: CrewShare], health: CrewShareHealth) {
        #if os(iOS)
        crewShareActivity.show(shares, health: health) { [weak self] groupID in
            self?.chatViewModel.groupStore.group(withID: groupID)?.name
        }
        #endif
    }

    private func crewSharesDidChange(_ shares: [Data: CrewShare], health: CrewShareHealth) {
        showCrewShareActivity(shares, health: health)
        if holdsNetworkForCrewShare, !crewLocationSharer.needsNetwork {
            holdsNetworkForCrewShare = false
            // The share ended, or lost its location access, while the app is in
            // the background: now do what going there would have done without it.
            if didEnterBackground, backgroundWakeLeaseCount == 0 {
                suspendNetworkForBackground()
            }
        }
    }

    private func suspendNetworkForBackground() {
        dependencies.setTorAppForeground(false)
        dependencies.torGoDormantOnBackground()
        chatViewModel.handleTorDidStop()
        dependencies.disconnectNostrRelays()
    }

    #if DEBUG
    /// Constructs an isolated runtime for `--ui-testing` launches using an
    /// ephemeral in-memory keychain, per-launch `UserDefaults` suite, and a
    /// `BLEService` with CoreBluetooth managers disabled so system permission
    /// alerts and background networking never interfere with XCUITest.
    static func makeForUITesting() -> AppRuntime {
        let keychain = PreviewKeychainManager()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let identityManager = SecureIdentityStateManager(keychain)
        let transport = BLEService(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            initializeBluetoothManagers: false
        )
        let defaults = TestEnvironment.appUserDefaults
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitchat-ui-tests-\(UUID().uuidString)")
        let wallet = CashuWalletStore(
            keychain: keychain,
            fileStore: AppSupportFileStore(
                fileURL: tempDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            )
        )
        let radarStore = CrewRadarStore()
        let triBand = TriBandRadioCoordinator(
            uwbService: UWBRangingService(userDefaults: defaults),
            wifiBulkService: WiFiBulkTransferService(userDefaults: defaults),
            loraBridgeService: LoRaBridgeService(userDefaults: defaults),
            crewRadarStore: radarStore
        )
        let locationManager = LocationChannelManager(storage: defaults)
        let networkActivation = NetworkActivationService.makeForUITesting(storage: defaults)
        let pushWakeup = PushWakeupService(
            keychain: keychain,
            defaults: defaults,
            dependencies: .uiTesting
        )
        #if os(iOS)
        let isolatedServices = AppViewServices(
            bridgeService: BridgeService(defaults: defaults),
            cashuWalletStore: wallet,
            triBandRadioCoordinator: triBand,
            crewRadarStore: radarStore,
            locationStateManager: locationManager,
            networkActivationService: networkActivation,
            pushWakeupService: pushWakeup,
            systemPTTChannelManager: SystemPTTChannelManager(isRuntimeAvailable: { false })
        )
        #else
        let isolatedServices = AppViewServices(
            bridgeService: BridgeService(defaults: defaults),
            cashuWalletStore: wallet,
            triBandRadioCoordinator: triBand,
            crewRadarStore: radarStore,
            locationStateManager: locationManager,
            networkActivationService: networkActivation,
            pushWakeupService: pushWakeup
        )
        #endif
        return AppRuntime(
            keychain: keychain,
            idBridge: idBridge,
            sharedContentStore: SharedContentStore(defaults: defaults),
            dependencies: .uiTesting(locationManager: locationManager),
            transport: transport,
            nostrTransport: nil,
            userDefaults: defaults,
            viewServices: isolatedServices
        )
    }
    #endif

    func start() {
        if !dependencies.isApplicationBackgrounded() && (didEnterBackground || !chatViewModel.isAppActive) {
            restoreForegroundFromBackground(includeActiveNotifications: false)
        }
        guard chatViewModel.networkActivationAllowed else { return }
        guard !started else {
            routes.checkForSharedContent()
            return
        }

        started = true
        dependencies.attachNotificationDelegate(self)
        dependencies.registerNotificationCategories()
        if dependencies.shouldRequestNotificationsAtStart() {
            dependencies.requestNotificationAuthorization()
        }
        dependencies.configureVerification(chatViewModel.meshService)

        let buildQR = dependencies.buildMyQRString
        let initialNickname = chatViewModel.nickname
        let initialNpub = try? chatViewModel.idBridge.getCurrentNostrIdentity()?.npub
        Task { @MainActor in
            _ = buildQR(initialNickname, initialNpub)
        }

        dependencies.startNetworkActivation()
        syncInitialTorStatusIfNeeded()
        dependencies.startGeohashPresence()
        routes.drainPendingHandoffs()
        routes.checkForSharedContent()
        dependencies.performMediaMaintenance()
        let refreshPush = dependencies.refreshPushRegistrationIfNeeded
        Task { await refreshPush() }
        #if os(iOS)
        scheduleBackgroundRefreshIfNeeded()
        #endif
    }

    func handleOpenURL(_ url: URL, inviteSceneID: UUID? = nil) {
        routes.handleOpenURL(url, inviteSceneID: inviteSceneID)
    }

    func handleNotificationResponse(
        identifier: String,
        actionIdentifier: String = UNNotificationDefaultActionIdentifier,
        userInfo: [AnyHashable: Any],
        isRemote: Bool = false
    ) {
        handleSettledNotificationResponse(
            identifier: identifier,
            actionIdentifier: actionIdentifier,
            payload: NotificationPayload(userInfo: userInfo),
            isRemote: isRemote
        )
    }

    func handleNotificationResponse(
        identifier: String,
        actionIdentifier: String = UNNotificationDefaultActionIdentifier,
        payload: NotificationPayload,
        isRemote: Bool = false
    ) async {
        guard chatViewModel.networkActivationAllowed else { return }
        if actionIdentifier != NotificationService.waveActionID,
           (payload.isWakeup || payload.handoffID != nil),
           !chatViewModel.backgroundWakeStoresAreReady {
            // Cold-launched push taps can run before persisted Noise/Nostr
            // bindings settle; wait so `accountDMConversationKey` opens the
            // canonical 64-hex Noise thread instead of a split `nostr_` alias.
            let ready = await chatViewModel.waitForBackgroundWakeStoresReady(
                timeoutSeconds: dependencies.pushHandoffStoreWaitTimeout()
            )
            // A handoff is one-shot. Leave it on disk if startup used up the
            // wait budget; a later foreground drain or tap can retry safely.
            guard ready, !Task.isCancelled else { return }
        }
        handleSettledNotificationResponse(
            identifier: identifier,
            actionIdentifier: actionIdentifier,
            payload: payload,
            isRemote: isRemote
        )
    }

    private func handleSettledNotificationResponse(
        identifier: String,
        actionIdentifier: String,
        payload: NotificationPayload,
        isRemote: Bool
    ) {
        guard chatViewModel.networkActivationAllowed,
              let route = NotificationResponseRoute(
                  identifier: identifier,
                  actionIdentifier: actionIdentifier,
                  payload: payload,
                  isRemote: isRemote
              ) else { return }
        routes.handle(route)
    }

    func presentationOptions(
        forNotificationIdentifier identifier: String,
        userInfo: [AnyHashable: Any]
    ) async -> UNNotificationPresentationOptions {
        routes.presentationOptions(forNotificationIdentifier: identifier, userInfo: userInfo)
    }

    func presentationOptions(
        forNotificationIdentifier identifier: String,
        payload: NotificationPayload
    ) async -> UNNotificationPresentationOptions {
        routes.presentationOptions(forNotificationIdentifier: identifier, payload: payload)
    }

    func handleDidBecomeActiveNotification() {
        if !dependencies.isApplicationBackgrounded() && (didEnterBackground || !chatViewModel.isAppActive) {
            restoreForegroundFromBackground(includeActiveNotifications: false)
        }
        guard chatViewModel.networkActivationAllowed else { return }
        chatViewModel.handleDidBecomeActive()
        routes.drainPendingHandoffs()
        routes.clearSuppressedExtensionNotifications()
        flushDeferredBackgroundGeoWorkIfNeeded()
        routes.checkForSharedContent()
        chatViewModel.installMultiDeviceSelfCopyPolicy(hasLinkedDevices: dependencies.hasLinkedDevices)
        let syncCashu = dependencies.syncPendingCashuWithMints
        let refreshPush = dependencies.refreshPushRegistrationIfNeeded
        Task { await syncCashu() }
        Task { await refreshPush() }
    }

    #if os(macOS)
    func handleMacDidBecomeActiveNotification() {
        chatViewModel.setAppActive(true)
        if chatViewModel.networkActivationAllowed {
            chatViewModel.pruneAllExpiredPrivateMessages()
        }
        handleDidBecomeActiveNotification()
        flushPendingNostrDeliveries()
    }
    #endif

    private var isBackgroundedForWork: Bool {
        (!chatViewModel.isAppActive && !isTemporarilyInactiveFromForeground)
            || didEnterBackground
            || dependencies.isApplicationBackgrounded()
    }

    private func flushDeferredBackgroundGeoWorkIfNeeded() {
        guard hasDeferredBackgroundGeoWork,
              chatViewModel.networkActivationAllowed,
              dependencies.activationAllowed() else { return }
        hasDeferredBackgroundGeoWork = false
        dependencies.prefetchGeoRelays()
        chatViewModel.ensureCurrentGeohashSubscribed()
    }

    /// Executes a privacy-preserving silent push wake-up fetch: briefly wakes
    /// Nostr DM relays (and Tor on demand when Tor is enabled), lets inbound
    /// kind-1059 envelopes decrypt & post local notifications, flushes
    /// encrypted history, and connects/restores dormancy cleanly on exit.
    func handleSilentPushWakeup(userInfo _: [AnyHashable: Any]) async -> PushWakeupFetchOutcome {
        guard dependencies.isPushWakeupEnabled(),
              chatViewModel.networkActivationAllowed else {
            return .noData
        }

        var didStartColdNetworkActivation = false
        var didEnterRelaySync = false
        defer {
            if !holdsNetworkForCrewShare && didStartColdNetworkActivation && !didEnterRelaySync && backgroundWakeLeaseCount == 0 && isBackgroundedForWork {
                dependencies.disconnectNostrRelays()
                didEnterBackground = true
            }
        }

        if !dependencies.activationAllowed() {
            // On cold background launches `runtime.start()` has not run yet, so
            // settle persisted stores before enabling network activation.
            await chatViewModel.waitForBackgroundWakeStoresReady()
            await Task.yield()
            guard !Task.isCancelled else { return .failed }
            guard dependencies.isPushWakeupEnabled(),
                  chatViewModel.networkActivationAllowed else {
                return .noData
            }
            didStartColdNetworkActivation = true
            dependencies.startNetworkActivation()
        }

        return await dependencies.performPushBackgroundWakeFetch(18.0) { [weak self] in
            guard let self, !Task.isCancelled else { return nil }
            didEnterRelaySync = true
            return await self.performBackgroundWakeRelaySync()
        }
    }

    private func performBackgroundWakeRelaySync() async -> Int? {
        backgroundWakeLeaseCount += 1
        defer {
            backgroundWakeLeaseCount = max(0, backgroundWakeLeaseCount - 1)
            if holdsNetworkForCrewShare {
                backgroundWakeOwnsTorForeground = false
                hasRebuiltTorSessionForBackgroundWake = false
            } else if backgroundWakeLeaseCount == 0 && !chatViewModel.isAppActive && !isTemporarilyInactiveFromForeground {
                dependencies.disconnectNostrRelays()
                didEnterBackground = true
                if backgroundWakeOwnsTorForeground {
                    backgroundWakeOwnsTorForeground = false
                    dependencies.setTorAppForeground(false)
                    dependencies.torGoDormantOnBackground()
                    chatViewModel.handleTorDidStop()
                }
                hasRebuiltTorSessionForBackgroundWake = false
            }
        }

        await chatViewModel.waitForBackgroundWakeStoresReady()
        guard !Task.isCancelled else { return nil }
        guard dependencies.isPushWakeupEnabled(),
              chatViewModel.networkActivationAllowed else {
            return 0
        }
        guard dependencies.activationAllowed() else { return nil }

        var didRebuildTorSession = false
        let wasBackgrounded = !chatViewModel.isAppActive && !isTemporarilyInactiveFromForeground
        if wasBackgrounded && dependencies.torEnforced() && dependencies.torIsAutoStartAllowed() {
            let wakeLifecycleGen = backgroundWakeLifecycleGeneration
            let torWasAlreadyReady = dependencies.torIsReady()
            if !backgroundWakeOwnsTorForeground {
                backgroundWakeOwnsTorForeground = true
                dependencies.setTorAppForeground(true)
                if !torWasAlreadyReady {
                    dependencies.torEnsureRunningOnForeground()
                }
            }
            let ready = await dependencies.torAwaitReady(dependencies.torWakeReadyTimeoutSeconds)
            guard !Task.isCancelled else { return nil }
            guard dependencies.isPushWakeupEnabled(),
                  chatViewModel.networkActivationAllowed else {
                return 0
            }
            guard dependencies.activationAllowed() else { return nil }
            if backgroundWakeLifecycleGeneration != wakeLifecycleGen {
                // Lifecycle transitioned while waiting on Tor. Fail closed if
                // Tor is not ready or the app moved back to background; when
                // foreground took over and Tor is ready, yield connection
                // management to `foregroundTorReconnectTask`.
                guard ready || dependencies.torIsReady(),
                      !isBackgroundedForWork else {
                    return nil
                }
                return 0
            }
            guard backgroundWakeOwnsTorForeground,
                  ready || dependencies.torIsReady() else {
                return nil
            }
            if !torWasAlreadyReady && !hasRebuiltTorSessionForBackgroundWake {
                hasRebuiltTorSessionForBackgroundWake = true
                didRebuildTorSession = true
                dependencies.rebuildTorURLSession()
            }
        }

        let beforeMessageCount = chatViewModel.privateChats.values.reduce(0) { $0 + $1.count }
        if didRebuildTorSession {
            dependencies.resetAllNostrConnections()
        } else {
            dependencies.connectNostrRelays()
        }
        chatViewModel.nostrCoordinator.subscriptions.ensureNostrMessageHandlingSubscribed()
        await dependencies.sleepForPushWakeup(dependencies.pushWakeupSyncDurationSeconds)
        guard !Task.isCancelled else { return nil }
        let afterMessageCount = chatViewModel.privateChats.values.reduce(0) { $0 + $1.count }
        if chatViewModel.hasUnsavedPrivateHistoryChanges || afterMessageCount != beforeMessageCount {
            chatViewModel.flushPersistedPrivateHistorySynchronously()
        }
        return max(0, afterMessageCount - beforeMessageCount)
    }

    /// Executes periodic background refresh work: always refreshes local BLE
    /// mesh discovery/advertising health (with zero internet/Tor/Nostr traffic
    /// when Push Wakeup is disabled or Stealth Mode is active), and runs the
    /// silent push Nostr relay sync when enabled.
    func performBackgroundRefreshWork() async -> PushWakeupFetchOutcome {
        guard chatViewModel.networkActivationAllowed else { return .noData }
        (chatViewModel.meshService as? MeshBackgroundLifecycleControlling)?
            .performBackgroundMeshHealthRefresh()

        if dependencies.isPushWakeupEnabled() {
            return await handleSilentPushWakeup(userInfo: [:])
        }

        await dependencies.sleepForBackgroundMeshRefresh(
            dependencies.backgroundMeshRefreshSettleSeconds
        )
        return Task.isCancelled ? .failed : .noData
    }

    #if os(iOS)
    func handleBluetoothBackgroundRestorationLaunch(
        centralIdentifiers: [String],
        peripheralIdentifiers: [String]
    ) {
        guard chatViewModel.networkActivationAllowed else { return }
        (chatViewModel.meshService as? MeshBackgroundLifecycleControlling)?
            .noteBackgroundRestorationLaunch(
                centralIdentifiers: centralIdentifiers,
                peripheralIdentifiers: peripheralIdentifiers
            )
        scheduleBackgroundRefreshIfNeeded()
    }

    func handleBackgroundRefreshTask(_ task: BGAppRefreshTask) async {
        scheduleBackgroundRefreshIfNeeded()
        final class RefreshState: Sendable {
            private struct State: Sendable {
                var completed = false
                var expired = false
                var expirationFallback: Task<Void, Never>?
            }

            private let state = Mutex(State())

            func claimCompletion() -> Bool {
                state.withLock { state in
                    guard !state.completed else { return false }
                    state.completed = true
                    return true
                }
            }

            func markExpired() {
                state.withLock { $0.expired = true }
            }

            func replaceFallback(_ fallback: Task<Void, Never>) -> Task<Void, Never>? {
                state.withLock { state in
                    let previous = state.expirationFallback
                    state.expirationFallback = fallback
                    return previous
                }
            }

            func takeFallbackAndReadExpired() -> (fallback: Task<Void, Never>?, expired: Bool) {
                state.withLock { state in
                    let fallback = state.expirationFallback
                    state.expirationFallback = nil
                    return (fallback, state.expired)
                }
            }
        }
        let refreshState = RefreshState()
        nonisolated(unsafe) let refreshTask = task
        let completeOnce: @Sendable (Bool) -> Void = { success in
            guard refreshState.claimCompletion() else { return }
            refreshTask.setTaskCompleted(success: success)
        }
        let workTask = Task { @MainActor [weak self] in
            guard let self else { return PushWakeupFetchOutcome.failed }
            return await self.performBackgroundRefreshWork()
        }
        let expirationHandler: @Sendable () -> Void = {
            refreshState.markExpired()
            workTask.cancel()
            let fallback = Task.detached {
                try? await Task.sleep(for: .seconds(1))
                completeOnce(false)
            }
            let previous = refreshState.replaceFallback(fallback)
            previous?.cancel()
        }
        task.expirationHandler = expirationHandler
        let outcome = await workTask.value
        task.expirationHandler = nil
        let (fallback, didExpire) = refreshState.takeFallbackAndReadExpired()
        fallback?.cancel()
        completeOnce(!didExpire && outcome != .failed)
    }

    func scheduleBackgroundRefreshIfNeeded() {
        guard !TestEnvironment.isRunningTests,
              chatViewModel.networkActivationAllowed else {
            return
        }
        // Always schedule local background refresh so long-idle iOS devices
        // periodically heal BLE scanning/advertising/pending-connect state
        // (even offline or with Push Wakeup off). Nostr/Tor sync inside the
        // task remains strictly gated on Push Wakeup + non-Stealth posture.
        let request = BGAppRefreshTaskRequest(identifier: PushWakeupSettings.bgRefreshTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
    #endif

    private func restoreForegroundFromBackground(includeActiveNotifications: Bool) {
        chatViewModel.setAppActive(true)
        holdsNetworkForCrewShare = false
        backgroundWakeLifecycleGeneration &+= 1
        isTemporarilyInactiveFromForeground = false
        backgroundWakeOwnsTorForeground = false
        hasRebuiltTorSessionForBackgroundWake = false
        // Always restore foreground state and BLE mesh before checking the
        // internet activation gate: returning from background while offline
        // must never trap `TorManager.isAppForeground == false` or leave
        // offline BLE mesh stopped.
        dependencies.setTorAppForeground(true)
        chatViewModel.meshService.startServices()
        let wasInBackground = didEnterBackground
        didEnterBackground = false
        guard chatViewModel.networkActivationAllowed else { return }

        flushDeferredBackgroundGeoWorkIfNeeded()

        let activationAllowed = dependencies.activationAllowed()
        let userTorEnabled = dependencies.userTorEnabled()
        let torAutoStartAllowed = dependencies.torIsAutoStartAllowed()
        let needsDormantTorRecovery = !wasInBackground
            && foregroundTorReconnectTask == nil
            && activationAllowed
            && userTorEnabled
            && torAutoStartAllowed
            && !dependencies.torIsReadyOrStarting()

        let reconnectAction = Self.resolveForegroundNostrReconnectAction(
            didEnterBackground: wasInBackground || needsDormantTorRecovery,
            activationAllowed: activationAllowed,
            userTorEnabled: userTorEnabled,
            torAutoStartAllowed: torAutoStartAllowed
        )

        switch reconnectAction {
        case .none:
            if foregroundTorReconnectTask == nil,
               activationAllowed,
               !dependencies.isNostrDMRelayConnected(),
               (!userTorEnabled || dependencies.torIsReady()) {
                dependencies.recoverFailedNostrRelays()
                dependencies.connectNostrRelays()
            }
        case .reconnectDirect:
            cancelForegroundTorReconnectTask()
            dependencies.rebuildTorURLSession()
            dependencies.resetAllNostrConnections()
        case .awaitTorAndReconnect:
            cancelForegroundTorReconnectTask()
            let reconnectGen = foregroundTorReconnectGeneration
            dependencies.rebuildTorURLSession()
            if !dependencies.torIsReady() {
                dependencies.torEnsureRunningOnForeground()
            }
            foregroundTorReconnectTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.foregroundTorReconnectGeneration == reconnectGen {
                        self.foregroundTorReconnectTask = nil
                    }
                }
                let ready = await self.dependencies.torAwaitReady(TorManager.defaultBootstrapTimeout)
                guard !Task.isCancelled,
                      ready,
                      !self.didEnterBackground,
                      self.chatViewModel.networkActivationAllowed,
                      self.dependencies.activationAllowed(),
                      self.dependencies.userTorEnabled() else { return }
                self.dependencies.resetAllNostrConnections()
            }
        }

        if includeActiveNotifications {
            chatViewModel.pruneAllExpiredPrivateMessages()
            chatViewModel.handleDidBecomeActive()
            routes.drainPendingHandoffs()
            flushPendingNostrDeliveries()
            routes.checkForSharedContent()
        }
    }

    #if os(iOS)
    func handleScenePhaseChange(_ newPhase: ScenePhase) {
        switch newPhase {
        case .background:
            cancelForegroundTorReconnectTask()
            backgroundWakeLifecycleGeneration &+= 1
            isTemporarilyInactiveFromForeground = false
            backgroundWakeOwnsTorForeground = false
            hasRebuiltTorSessionForBackgroundWake = false
            chatViewModel.flushPersistedPrivateHistorySynchronously()
            let shouldPersistPrivateHistory =
                PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults)
            if Self.shouldManageEncryptedMediaCacheForCurrentRuntime() {
                if !shouldPersistPrivateHistory {
                    BlossomMediaService.clearEncryptedRemoteMediaCache()
                    if !TestEnvironment.isRunningTests {
                        BLEIncomingFileStore.shared.purgeManagedMediaForPrivacyMode()
                    }
                } else {
                    chatViewModel.cleanupUnpersistedEphemeralBLEMedia()
                }
            }
            if shouldPersistPrivateHistory {
                BLEIncomingFileStore.activeForLifecycle?.flushPersistedReceiptsIfNeeded()
            }
            chatViewModel.setAppActive(false)
            dependencies.endLocationLiveRefresh()
            chatViewModel.endGeohashSampling()
            holdsNetworkForCrewShare = crewLocationSharer.needsNetwork
            if !holdsNetworkForCrewShare {
                suspendNetworkForBackground()
            }
            if chatViewModel.hasUnsavedPrivateHistoryChanges {
                chatViewModel.flushPersistedPrivateHistorySynchronously()
            }
            scheduleBackgroundRefreshIfNeeded()
            didEnterBackground = true

        case .active:
            restoreForegroundFromBackground(includeActiveNotifications: true)

        case .inactive:
            isTemporarilyInactiveFromForeground = !didEnterBackground && !dependencies.isApplicationBackgrounded()
            chatViewModel.setAppActive(false)

        @unknown default:
            break
        }
    }
    #elseif os(macOS)
    func handleMacSystemWake() {
        guard chatViewModel.networkActivationAllowed else { return }
        chatViewModel.pruneAllExpiredPrivateMessages()
        guard dependencies.activationAllowed() else { return }
        cancelForegroundTorReconnectTask()
        dependencies.disconnectNostrRelays()
        if dependencies.userTorEnabled() && dependencies.torIsAutoStartAllowed() {
            let reconnectGen = foregroundTorReconnectGeneration
            dependencies.rebuildTorURLSession()
            dependencies.torGoDormantOnBackground()
            chatViewModel.handleTorDidStop()
            dependencies.torEnsureRunningOnForeground()
            foregroundTorReconnectTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.foregroundTorReconnectGeneration == reconnectGen {
                        self.foregroundTorReconnectTask = nil
                    }
                }
                let ready = await self.dependencies.torAwaitReady(TorManager.defaultBootstrapTimeout)
                guard !Task.isCancelled,
                      ready,
                      self.chatViewModel.networkActivationAllowed,
                      self.dependencies.activationAllowed(),
                      self.dependencies.userTorEnabled() else { return }
                self.dependencies.resetAllNostrConnections()
            }
        } else {
            dependencies.rebuildTorURLSession()
            dependencies.resetAllNostrConnections()
        }
    }
    #endif

    private static func shouldManageEncryptedMediaCacheForCurrentRuntime() -> Bool {
        !TestEnvironment.isRunningTests || BlossomMediaCacheTestScope.directoryOverride != nil
    }

    func applicationWillTerminate() {
        cancelForegroundTorReconnectTask()
        chatViewModel.flushPersistedPrivateHistorySynchronously()
        let shouldPersistPrivateHistory =
            PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults)
        if Self.shouldManageEncryptedMediaCacheForCurrentRuntime() {
            if !shouldPersistPrivateHistory {
                BlossomMediaService.clearEncryptedRemoteMediaCache()
                if !TestEnvironment.isRunningTests {
                    BLEIncomingFileStore.shared.purgeManagedMediaForPrivacyMode()
                }
            } else {
                chatViewModel.invalidateUnpersistedEncryptedRemoteMedia()
                chatViewModel.cleanupUnpersistedEphemeralBLEMedia()
            }
        }
        chatViewModel.applicationWillTerminate()
        if let localMediaStore = BLEIncomingFileStore.activeForLifecycle {
            if !shouldPersistPrivateHistory {
                (chatViewModel.meshService as? PanicResettingTransport)?
                    .suspendForPanicReset()
                chatViewModel.mediaTransferCoordinator.resetForPanic()
                chatViewModel.liveVoiceCoordinator.cancelActiveBurstsForMediaWipe()
                chatViewModel.prepareForLocalMediaWipe()
                VoiceNotePlaybackCoordinator.shared.stopAllForPanic()
                localMediaStore.clearAllMedia()
            } else {
                localMediaStore.flushPersistedReceiptsIfNeeded()
            }
        }
    }
}

private extension AppRuntime {
    func bindRuntimeObservers() {
        dependencies.activationAllowedPublisher()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] allowed in
                guard let self else { return }
                if !allowed {
                    if !self.dependencies.activationAllowed() {
                        self.chatViewModel.handleTorDidStop()
                    }
                    return
                }
                guard self.chatViewModel.networkActivationAllowed else { return }
                self.chatViewModel.ensureNostrMessageHandlingSubscribed()
                if self.isBackgroundedForWork {
                    self.hasDeferredBackgroundGeoWork = true
                    return
                }
                self.hasDeferredBackgroundGeoWork = false
                self.dependencies.prefetchGeoRelays()
                // Recover any active location channel or DM inbox subscription
                // whose subscribe() was dropped while offline or before default
                // relays were permitted.
                self.chatViewModel.ensureCurrentGeohashSubscribed()
            }
            .store(in: &cancellables)

        dependencies.nostrIsConnectedPublisher()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isConnected in
                self?.handleNostrRelayConnectionChanged(isConnected)
            }
            .store(in: &cancellables)

        dependencies.notificationCenter.publisher(for: .TorWillRestart)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard self?.chatViewModel.networkActivationAllowed == true
                else { return }
                self?.chatViewModel.handleTorWillRestart()
            }
            .store(in: &cancellables)

        dependencies.notificationCenter.publisher(for: .TorDidBecomeReady)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard self?.chatViewModel.networkActivationAllowed == true
                else { return }
                self?.chatViewModel.handleTorDidBecomeReady()
            }
            .store(in: &cancellables)

        dependencies.notificationCenter.publisher(for: .TorWillStart)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard self?.chatViewModel.networkActivationAllowed == true
                else { return }
                self?.chatViewModel.handleTorWillStart()
            }
            .store(in: &cancellables)

        dependencies.notificationCenter.publisher(for: .TorDidStop)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard self?.chatViewModel.networkActivationAllowed == true
                else { return }
                self?.chatViewModel.handleTorDidStop()
            }
            .store(in: &cancellables)

        dependencies.notificationCenter.publisher(for: .TorBootstrapDidStall)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard self?.chatViewModel.networkActivationAllowed == true
                else { return }
                self?.chatViewModel.handleTorBootstrapDidStall()
            }
            .store(in: &cancellables)

        dependencies.notificationCenter.publisher(for: .TorUserPreferenceChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard self?.chatViewModel.networkActivationAllowed == true
                else { return }
                self?.chatViewModel.handleTorPreferenceChanged()
            }
            .store(in: &cancellables)

        #if os(iOS)
        // The Live Activity names the crews only while previews are allowed.
        dependencies.notificationCenter.publisher(for: NotificationPrivacySettings.didChangeNotification)
            .merge(with: dependencies.notificationCenter.publisher(for: PrivacyModeSettings.didChangeNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                showCrewShareActivity(crewLocationSharer.shares, health: crewLocationSharer.health)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.userDidTakeScreenshotNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleScreenshotCaptured()
            }
            .store(in: &cancellables)
        #elseif os(macOS)
        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.chatViewModel.setAppActive(false)
            }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleMacSystemWake()
            }
            .store(in: &cancellables)
        #endif
    }

    func handleNostrRelayConnectionChanged(_ isConnected: Bool) {
        let becameConnected = isConnected && !lastNostrRelayConnectedState
        lastNostrRelayConnectedState = isConnected

        guard chatViewModel.networkActivationAllowed,
              started,
              becameConnected else { return }

        chatViewModel.ensureNostrMessageHandlingSubscribed()
        // Retry any pending/failed push gateway registration once Tor/relays
        // come online instead of waiting for the next foreground transition.
        let refreshPush = dependencies.refreshPushRegistrationIfNeeded
        Task { await refreshPush() }

        // Recover a subscription dropped during an offline launch. Durable
        // subscriptions replay on reconnect, so only create a missing one.
        chatViewModel.ensureCurrentGeohashSubscribed()
        chatViewModel.geoChannelCoordinator?.refreshSampling()
    }

    func syncInitialTorStatusIfNeeded() {
        if dependencies.torEnforced() &&
            dependencies.userTorEnabled() &&
            dependencies.torIsAutoStartAllowed() &&
            !dependencies.torIsReady() {
            chatViewModel.handleTorWillStart(torEnabled: true)
        } else if !dependencies.torEnforced() {
            SecureLogger.info("Development build: Tor bypass enabled.", category: .tor)
        }
    }

    func handleScreenshotCaptured() {
        let isLocationChannelActive: Bool = {
            if case .location = chatViewModel.activeChannel { return true }
            return false
        }()

        #if os(iOS)
        let splitLayoutShowsLocation = appChromeModel.splitLayoutShowsLocation
        #else
        let splitLayoutShowsLocation: Bool? = nil
        #endif

        switch Self.resolveScreenshotResponse(
            isAppInfoPresented: appChromeModel.isAppInfoPresented,
            hasPrivateChatOpen: chatViewModel.selectedPrivateChatPeer != nil,
            isLocationChannelActive: isLocationChannelActive,
            splitLayoutShowsLocation: splitLayoutShowsLocation
        ) {
        case .warnLocally:
            appChromeModel.triggerScreenshotPrivacyWarning()
        case .warnLocallyAndForwardToChat:
            appChromeModel.triggerScreenshotPrivacyWarning()
            chatViewModel.handleScreenshotCaptured()
        case .ignore:
            break
        case .forwardToChat:
            chatViewModel.handleScreenshotCaptured()
        }
    }

    func flushPendingNostrDeliveries() {
        // Group and GeoDM coordinators prune expired offline entries and retry
        // mesh deliveries before checking `isNostrDMRelayConnected()`, while
        // `retryUnconfirmedNostrMessages()` checks `isNostrDeliveryAllowed`.
        guard chatViewModel.networkActivationAllowed else { return }
        chatViewModel.messageRouter.retryUnconfirmedNostrMessages()
        chatViewModel.groupCoordinator.flushPendingNostrDeliveries()
        chatViewModel.privateConversationCoordinator.flushPendingGeohashDMs()
    }
}

// MARK: - Screenshot routing

extension AppRuntime {
    /// What a screenshot triggers. Nothing on this table sends anything to
    /// a public channel (see `ChatLifecycleCoordinator.handleScreenshotCaptured`).
    enum ScreenshotCaptureResponse: Equatable {
        /// Show the local location-privacy alert; nothing is sent anywhere.
        case warnLocally
        /// Both a location surface and an open DM are visible side by side:
        /// warn locally about the location and notify the DM peer.
        case warnLocallyAndForwardToChat
        /// Do nothing. App Info holds no conversation or location content.
        case ignore
        /// Hand to the chat layer: a DM notice goes to the peer when a
        /// secure session exists; public timelines stay silent. Mesh
        /// deliberately gets no local alert either — a mesh screenshot
        /// reveals no place and triggers no send, so there is nothing to
        /// warn about, and alerting on every screenshot would train people
        /// to dismiss the one alert that matters (the location one).
        case forwardToChat
    }

    /// Pure decision table so the screenshot routing is testable without a
    /// runtime.
    nonisolated static func resolveScreenshotResponse(
        isAppInfoPresented: Bool,
        hasPrivateChatOpen: Bool,
        isLocationChannelActive: Bool,
        splitLayoutShowsLocation: Bool? = nil
    ) -> ScreenshotCaptureResponse {
        if isAppInfoPresented { return .ignore }
        if let splitLayoutShowsLocation {
            if splitLayoutShowsLocation {
                return hasPrivateChatOpen ? .warnLocallyAndForwardToChat : .warnLocally
            }
            return .forwardToChat
        }
        // A geohash timeline screenshot still reveals a place — warn the
        // person taking it, locally.
        if !hasPrivateChatOpen, isLocationChannelActive { return .warnLocally }
        return .forwardToChat
    }
}

// MARK: - Foreground Nostr reconnection

extension AppRuntime {
    enum ForegroundNostrReconnectAction: Equatable {
        case none
        case reconnectDirect
        case awaitTorAndReconnect
    }

    /// Pure decision table for foreground Nostr recovery after `.background`
    /// disconnected relay sockets. Everyday Mode (Tor off) must reconnect
    /// directly instead of gating on `TorManager.isAutoStartAllowed()`.
    nonisolated static func resolveForegroundNostrReconnectAction(
        didEnterBackground: Bool,
        activationAllowed: Bool,
        userTorEnabled: Bool,
        torAutoStartAllowed: Bool
    ) -> ForegroundNostrReconnectAction {
        guard didEnterBackground, activationAllowed else { return .none }
        if userTorEnabled {
            return torAutoStartAllowed ? .awaitTorAndReconnect : .none
        }
        return .reconnectDirect
    }
}
