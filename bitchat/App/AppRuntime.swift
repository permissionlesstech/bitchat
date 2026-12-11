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
import os
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Runtime service seams injected into `AppRuntime` so startup, lifecycle,
/// foreground reconnect, and background dormancy can be tested deterministically
/// without touching global singletons.
@MainActor
struct AppRuntimeDependencies {
    var locationManager: () -> LocationChannelManager
    var boardArrivals: () -> AnyPublisher<BoardPostPacket, Never>
    var boardWipes: () -> AnyPublisher<Void, Never>
    var prefetchGeoRelays: () -> Void
    var attachNotificationDelegate: (AppRuntime) -> Void
    var configureVerification: (Transport) -> Void
    var buildMyQRString: (_ nickname: String, _ npub: String?) -> String?
    var startNetworkActivation: () -> Void
    var startGeohashPresence: () -> Void
    var activationAllowedPublisher: () -> AnyPublisher<Bool, Never>
    var nostrIsConnectedPublisher: () -> AnyPublisher<Bool, Never>
    var torEnforced: () -> Bool
    var torIsAutoStartAllowed: () -> Bool
    var performMediaMaintenance: () -> Void
    var registerNotificationCategories: () -> Void = { NotificationService.shared.registerCategories() }
    var requestNotificationAuthorization: () -> Void = { NotificationService.shared.requestAuthorization() }
    var shouldRequestNotificationsAtStart: () -> Bool = { !OnboardingState.shouldPresent() }
    var clearDeliveredNotifications: (Set<String>) -> Void = {
        NotificationService.shared.removeDeliveredNotifications(forThreadIdentifiers: $0)
    }
    var clearDeliveredNotificationIDs: ([String]) -> Void = {
        NotificationService.shared.removeDeliveredNotifications(withIdentifiers: $0)
    }
    var consumePushAuthenticatedHandoff: (_ id: String, _ expectedRecipientPubkeyHex: String, _ nostrPrivateKey: Data) -> PushAuthenticatedHandoff? = { id, expectedRecipient, nostrPrivateKey in
        PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
            id: id,
            expectedRecipientPubkeyHex: expectedRecipient,
            nostrPrivateKey: nostrPrivateKey
        )
    }
    var drainPushAuthenticatedHandoffs: (_ expectedRecipientPubkeyHex: String, _ nostrPrivateKey: Data) -> [PushAuthenticatedHandoff] = { expectedRecipient, nostrPrivateKey in
        PushNotificationExtensionBridge.drainAuthenticatedHandoffContents(
            expectedRecipientPubkeyHex: expectedRecipient,
            nostrPrivateKey: nostrPrivateKey
        )
    }
    var activationAllowed: () -> Bool = { NetworkActivationService.shared.activationAllowed }
    var userTorEnabled: () -> Bool = { NetworkActivationService.shared.userTorEnabled }
    var disconnectNostrRelays: () -> Void = { NostrRelayManager.shared.disconnect() }
    var connectNostrRelays: () -> Void = { NostrRelayManager.shared.connect() }
    var recoverFailedNostrRelays: () -> Void = { NostrRelayManager.shared.recoverFailedRelays() }
    var isNostrDMRelayConnected: () -> Bool = { NostrRelayManager.shared.isDMRelayConnected }
    var resetAllNostrConnections: () -> Void = { NostrRelayManager.shared.resetAllConnections() }
    var rebuildTorURLSession: () -> Void = { TorURLSession.shared.rebuild() }
    var configurePushExtensionSyncProviders: (
        _ blockedNostrPubkeys: @escaping () -> Set<String>,
        _ isFingerprintBlocked: @escaping (String) -> Bool,
        _ nostrKeyMapping: @escaping () -> [PeerID: String]
    ) -> Void = { blocked, fpBlocked, keyMap in
        PushWakeupService.shared.configureExtensionSyncProviders(
            blockedNostrPubkeys: blocked,
            isFingerprintBlocked: fpBlocked,
            nostrKeyMapping: keyMap
        )
    }
    var refreshPushRegistrationIfNeeded: () async -> Void = {
        await PushWakeupService.shared.refreshRegistrationIfNeeded()
    }
    var addCrewInviteFavorite: (_ noiseKey: Data, _ nostrNpub: String?, _ nickname: String) -> Void = { noiseKey, npub, nickname in
        FavoritesPersistenceService.shared.addFavorite(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: npub,
            peerNickname: nickname
        )
    }
    var hasLinkedDevices: () -> Bool = { DeviceLinkingService.shared.hasLinkedDevices }
    var syncPendingCashuWithMints: () async -> Void = {
        await CashuWalletStore.shared.syncPendingWithMints(respectingRecoveryBackoff: true)
    }
    var performPushBackgroundWakeFetch: (_ budgetSeconds: TimeInterval, _ work: @escaping @MainActor @Sendable () async -> Int?) async -> PushWakeupFetchOutcome = { budget, work in
        await PushWakeupService.shared.performBackgroundWakeFetch(budgetSeconds: budget, fetchAction: work)
    }
    var torIsReady: () -> Bool = { TorManager.shared.isReady }
    var torIsReadyOrStarting: () -> Bool = { TorManager.shared.isReadyOrStarting }
    var setTorAppForeground: (Bool) -> Void = { TorManager.shared.setAppForeground($0) }
    var torGoDormantOnBackground: () -> Void = { TorManager.shared.goDormantOnBackground() }
    var torEnsureRunningOnForeground: () -> Void = { TorManager.shared.ensureRunningOnForeground() }
    var torRetryBootstrap: () -> Void = { TorManager.shared.retryBootstrap() }
    var notificationCenter: NotificationCenter = .default
    var torAwaitReady: (_ timeout: TimeInterval) async -> Bool = { timeout in
        await TorManager.shared.awaitReady(timeout: timeout)
    }
    #if os(iOS)
    var endLocationLiveRefresh: () -> Void = { LocationStateManager.shared.endLiveRefresh(force: true) }
    #endif
    var isApplicationBackgrounded: () -> Bool = {
        #if os(iOS)
        UIApplication.shared.applicationState == .background
        #else
        false
        #endif
    }
    var isPushWakeupEnabled: () -> Bool = {
        PushWakeupSettings.isEnabled() && PrivacyModeSettings.mode != .stealth
    }
    var torWakeReadyTimeoutSeconds: TimeInterval = 10.0
    var pushWakeupSyncDurationSeconds: TimeInterval = 6.0
    var sleepForPushWakeup: (_ duration: TimeInterval) async -> Void = { duration in
        guard duration > 0 else { return }
        try? await Task.sleep(for: .seconds(duration))
    }

    static func live() -> AppRuntimeDependencies {
        AppRuntimeDependencies(
            locationManager: { .shared },
            boardArrivals: { BoardStore.shared.postArrivals.eraseToAnyPublisher() },
            boardWipes: { BoardStore.shared.didWipe.eraseToAnyPublisher() },
            prefetchGeoRelays: { GeoRelayDirectory.shared.prefetchIfNeeded() },
            attachNotificationDelegate: { runtime in
                NotificationDelegate.shared.runtime = runtime
            },
            configureVerification: { transport in
                VerificationService.shared.configure(with: transport)
            },
            buildMyQRString: { nickname, npub in
                VerificationService.shared.buildMyQRString(nickname: nickname, npub: npub)
            },
            startNetworkActivation: { NetworkActivationService.shared.start() },
            startGeohashPresence: { GeohashPresenceService.shared.start() },
            activationAllowedPublisher: {
                NetworkActivationService.shared.$activationAllowed.eraseToAnyPublisher()
            },
            nostrIsConnectedPublisher: {
                NostrRelayManager.shared.$isConnected.eraseToAnyPublisher()
            },
            torEnforced: { TorManager.shared.torEnforced },
            torIsAutoStartAllowed: { TorManager.shared.isAutoStartAllowed() },
            performMediaMaintenance: {
                Task.detached(priority: .utility) {
                    let store = BLEIncomingFileStore.shared
                    store.expireAgedMedia()
                    store.migrateFileProtectionIfNeeded()
                }
            }
        )
    }
}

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
    let sharedContentImportModel: SharedContentImportModel
    let environmentModels: AppEnvironmentModels

    private let idBridge: NostrIdentityBridge
    private let dependencies: AppRuntimeDependencies
    private let userDefaults: UserDefaults
    private var cancellables = Set<AnyCancellable>()
    private var started = false
    private var lastNostrRelayConnectedState = false
    private var didHandleInitialNostrConnection = false

    private(set) var didEnterBackground = false
    private var isTemporarilyInactiveFromForeground = false
    private var backgroundWakeLifecycleGeneration: UInt64 = 0
    private var hasDeferredBackgroundGeoWork = false
    private var backgroundWakeLeaseCount = 0
    private var backgroundWakeOwnsTorForeground = false
    private var hasRebuiltTorSessionForBackgroundWake = false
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
        userDefaults: UserDefaults = .standard
    ) {
        if !TestEnvironment.isRunningTests {
            PrivacyModeSettings.migrateLegacyInstallIfNeeded()
            if PrivacyModeSettings.currentMode(in: userDefaults) == .stealth {
                NotificationService.shared.clearNearbyNotificationsForStealth()
            }
            ChatViewModelBootstrapper.deleteRetiredMeshSightingsData(from: .standard)
        }
        if Self.shouldManageEncryptedMediaCacheForCurrentRuntime(),
           !PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults) {
            BlossomMediaService.clearEncryptedRemoteMediaCache()
        }
        let dependencies = dependencies ?? .live()
        self.idBridge = idBridge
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
        dependencies.configurePushExtensionSyncProviders(
            { identityManager.getBlockedNostrPubkeys() },
            { identityManager.isBlocked(fingerprint: $0) },
            { [weak chatVMForPush] in chatVMForPush?.nostrKeyMapping ?? [:] }
        )
        let chatVMForPublicModel = self.chatViewModel
        self.publicChatModel = PublicChatModel(
            conversations: conversations,
            myPeerIDProvider: { [weak chatVMForPublicModel] in
                chatVMForPublicModel?.meshService.myPeerID
            }
        )
        self.privateInboxModel = PrivateInboxModel(conversations: conversations)
        self.locationChannelsModel = LocationChannelsModel(manager: locationManager)
        self.privateConversationModel = PrivateConversationModel(
            chatViewModel: self.chatViewModel,
            conversations: conversations,
            locationChannelsModel: self.locationChannelsModel,
            peerIdentityStore: peerIdentityStore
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
        self.sharedContentImportModel = sharedContentImportModel
        self.appChromeModel = AppChromeModel(
            chatViewModel: self.chatViewModel,
            privateInboxModel: self.privateInboxModel,
            onPanicWipe: { sharedContentImportModel.discardAll() }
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
            sharedContentImportModel: sharedContentImportModel
        )
        if !dependencies.isApplicationBackgrounded() && chatViewModel.networkActivationAllowed {
            dependencies.prefetchGeoRelays()
        }
        bindRuntimeObservers()
        appChromeModel.setOnRetryTor { [weak self] in
            self?.retryTorBootstrap()
        }
        dependencies.attachNotificationDelegate(self)
        dependencies.registerNotificationCategories()
    }

    func retryTorBootstrap() {
        guard chatViewModel.networkActivationAllowed,
              dependencies.activationAllowed(),
              dependencies.userTorEnabled() else {
            chatViewModel.handleTorDidStop()
            return
        }
        guard dependencies.torEnforced() else { return }
        cancelForegroundTorReconnectTask()
        let reconnectGen = foregroundTorReconnectGeneration
        dependencies.torRetryBootstrap()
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
                  !self.isBackgroundedForWork,
                  self.chatViewModel.networkActivationAllowed,
                  self.dependencies.activationAllowed(),
                  self.dependencies.userTorEnabled() else { return }
            self.dependencies.prefetchGeoRelays()
            self.dependencies.resetAllNostrConnections()
            self.chatViewModel.ensureCurrentGeohashSubscribed()
            self.chatViewModel.messageRouter.retryUnconfirmedNostrMessages()
            self.chatViewModel.groupCoordinator.flushPendingNostrDeliveries()
            self.chatViewModel.privateConversationCoordinator.flushPendingGeohashDMs()
        }
    }

    func start() {
        if !dependencies.isApplicationBackgrounded() && (didEnterBackground || !chatViewModel.isAppActive) {
            restoreForegroundFromBackground(includeActiveNotifications: false)
        }
        guard chatViewModel.networkActivationAllowed else { return }
        guard !started else {
            checkForSharedContent()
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
        let initialNpub = try? idBridge.getCurrentNostrIdentity()?.npub
        Task { @MainActor in
            _ = buildQR(initialNickname, initialNpub)
        }

        dependencies.startNetworkActivation()
        syncInitialTorStatusIfNeeded()
        dependencies.startGeohashPresence()
        drainPendingPushAuthenticatedHandoffs()
        checkForSharedContent()
        dependencies.performMediaMaintenance()
        let refreshPush = dependencies.refreshPushRegistrationIfNeeded
        Task { await refreshPush() }
    }

    func handleOpenURL(_ url: URL) {
        if url.scheme == "bitchat", url.host == "share" {
            checkForSharedContent()
            return
        }
        if let invite = FriendInvite.parse(url: url) {
            _ = chatViewModel.acceptFriendInvite(invite)
            return
        }
        if let crewInvite = CrewInvite.parse(url: url) {
            dependencies.addCrewInviteFavorite(
                crewInvite.inviterNoisePublicKey,
                crewInvite.inviterNostrNpub,
                crewInvite.inviterNickname
            )
            chatViewModel.addSystemMessage(
                String(
                    format: String(localized: "crew.invite.accepted", defaultValue: "Added %@ for crew #%@ — they can now add you over mesh or Nostr", comment: "System notice after opening a Crew invite link"),
                    locale: .current,
                    crewInvite.inviterNickname,
                    crewInvite.groupName
                )
            )
            return
        }
        if url.scheme?.lowercased() == "bitchat",
           url.host?.lowercased() == "geohash" {
            let geohash = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            if Geohash.isValidGeohash(geohash) {
                appChromeModel.dismissWalkieTalkie()
                chatViewModel.endPrivateChat()
                appChromeModel.requestPlaceChatMode()
                locationChannelsModel.teleport(to: geohash)
                publicChatModel.requestLanding()
                dependencies.clearDeliveredNotifications([NotificationService.geohashThreadID(for: geohash)])
            }
        }
    }

    func handleDidBecomeActiveNotification() {
        if !dependencies.isApplicationBackgrounded() && (didEnterBackground || !chatViewModel.isAppActive) {
            restoreForegroundFromBackground(includeActiveNotifications: false)
        }
        guard chatViewModel.networkActivationAllowed else { return }
        chatViewModel.handleDidBecomeActive()
        drainPendingPushAuthenticatedHandoffs()
        clearSuppressedExtensionNotifications()
        flushDeferredBackgroundGeoWorkIfNeeded()
        checkForSharedContent()
        let hasLinked = dependencies.hasLinkedDevices
        chatViewModel.messageRouter.nostrTransport?.shouldPublishMultiDeviceSelfCopies = {
            hasLinked()
        }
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
            if didStartColdNetworkActivation && !didEnterRelaySync && backgroundWakeLeaseCount == 0 && isBackgroundedForWork {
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
            if backgroundWakeLeaseCount == 0 && !chatViewModel.isAppActive && !isTemporarilyInactiveFromForeground {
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
        chatViewModel.flushPersistedPrivateHistorySynchronously()
        guard !Task.isCancelled else { return nil }
        let afterMessageCount = chatViewModel.privateChats.values.reduce(0) { $0 + $1.count }
        return max(0, afterMessageCount - beforeMessageCount)
    }

    #if os(iOS)
    func handleBackgroundRefreshTask(_ task: BGAppRefreshTask) async {
        scheduleBackgroundRefreshIfNeeded()
        let stateLock = OSAllocatedUnfairLock(initialState: (completed: false, expired: false))
        nonisolated(unsafe) let refreshTask = task
        let completeOnce: @Sendable (Bool) -> Void = { success in
            let shouldComplete = stateLock.withLock { state -> Bool in
                guard !state.completed else { return false }
                state.completed = true
                return true
            }
            guard shouldComplete else { return }
            refreshTask.setTaskCompleted(success: success)
        }
        let workTask = Task { @MainActor [weak self] in
            guard let self else { return PushWakeupFetchOutcome.failed }
            return await self.handleSilentPushWakeup(userInfo: [:])
        }
        let expirationFallbackLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        let expirationHandler: @Sendable () -> Void = {
            stateLock.withLock { $0.expired = true }
            workTask.cancel()
            let fallback = Task.detached {
                try? await Task.sleep(for: .seconds(1))
                completeOnce(false)
            }
            let previous = expirationFallbackLock.withLock { slot -> Task<Void, Never>? in
                let prev = slot
                slot = fallback
                return prev
            }
            previous?.cancel()
        }
        task.expirationHandler = expirationHandler
        let outcome = await workTask.value
        task.expirationHandler = nil
        expirationFallbackLock.withLock { $0 }?.cancel()
        let didExpire = stateLock.withLock { $0.expired }
        completeOnce(!didExpire && outcome != .failed)
    }

    func scheduleBackgroundRefreshIfNeeded() {
        guard PushWakeupSettings.isEnabled(),
              PrivacyModeSettings.currentMode(in: userDefaults) != .stealth else {
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: PushWakeupSettings.bgRefreshTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
    #endif

    private func restoreForegroundFromBackground(includeActiveNotifications: Bool) {
        chatViewModel.setAppActive(true)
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
            drainPendingPushAuthenticatedHandoffs()
            flushPendingNostrDeliveries()
            checkForSharedContent()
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
            if Self.shouldManageEncryptedMediaCacheForCurrentRuntime(),
               !PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults) {
                BlossomMediaService.clearEncryptedRemoteMediaCache()
            }
            chatViewModel.setAppActive(false)
            dependencies.setTorAppForeground(false)
            dependencies.torGoDormantOnBackground()
            chatViewModel.handleTorDidStop()
            dependencies.endLocationLiveRefresh()
            chatViewModel.endGeohashSampling()
            dependencies.disconnectNostrRelays()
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
        if Self.shouldManageEncryptedMediaCacheForCurrentRuntime() {
            if !PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults) {
                BlossomMediaService.clearEncryptedRemoteMediaCache()
            } else {
                chatViewModel.invalidateUnpersistedEncryptedRemoteMedia()
            }
        }
        chatViewModel.applicationWillTerminate()
    }

    func handleNotificationResponse(
        identifier: String,
        actionIdentifier: String = UNNotificationDefaultActionIdentifier,
        userInfo: [AnyHashable: Any],
        isRemote: Bool = false
    ) {
        guard chatViewModel.networkActivationAllowed else { return }
        if actionIdentifier == NotificationService.waveActionID {
            chatViewModel.sendMeshWave()
            return
        }

        if (userInfo["bitchat_wakeup"] as? Bool) != true,
           userInfo["bitchat_handoff_id"] == nil,
           (identifier.hasPrefix("private-") || identifier.hasPrefix("verify-")),
           let peerID = PeerID(str: userInfo["peerID"] as? String) {
            appChromeModel.dismissWalkieTalkie()
            appChromeModel.requestRootTab(.chats)
            chatViewModel.startPrivateChat(with: peerID)
            conversations.requestPrivateLanding()
            clearDeliveredNotifications(forPrivatePeer: peerID)
            return
        }

        if (userInfo["bitchat_wakeup"] as? Bool) == true || userInfo["bitchat_handoff_id"] != nil {
            appChromeModel.dismissWalkieTalkie()
            appChromeModel.requestRootTab(.chats)
            if let currentIdentity = try? idBridge.getCurrentNostrIdentity() {
                let expectedRecipient = currentIdentity.publicKeyHex.lowercased()
                var openedPeerID: PeerID?

                if let handoffID = userInfo["bitchat_handoff_id"] as? String,
                   let handoff = dependencies.consumePushAuthenticatedHandoff(
                       handoffID,
                       expectedRecipient,
                       currentIdentity.privateKey
                   ) {
                    if handoff.isGroupMessage != true {
                        let senderHex = handoff.senderPubkeyHex.lowercased()
                        let targetPeerID = chatViewModel.accountDMConversationKey(
                            for: senderHex, fallback: PeerID(str: handoff.peerID)
                        )
                        chatViewModel.registerNostrKeyMapping(senderHex, for: targetPeerID)
                        let resolvedPeerID = ingestPushAuthenticatedHandoff(
                            handoff,
                            currentIdentity: currentIdentity,
                            preferredPeerID: targetPeerID,
                            markAsRead: false
                        ) ?? targetPeerID
                        chatViewModel.startPrivateChat(with: resolvedPeerID)
                        let nonEmptyEmbeddedID = handoff.embeddedMessageID.flatMap { $0.isEmpty ? nil : $0 }
                        let nonEmptyRumorID = handoff.rumorID.flatMap { $0.isEmpty ? nil : $0 }
                        if let msgID = nonEmptyEmbeddedID ?? nonEmptyRumorID,
                           !chatViewModel.hasHandledRead(msgID, in: resolvedPeerID) {
                            conversations.recordSessionUnreadAnchor(msgID, for: .directPeer(resolvedPeerID))
                        }
                        chatViewModel.markPrivateChatRead(resolvedPeerID)
                        openedPeerID = resolvedPeerID
                    }
                }

                // Also drain any sibling push-decrypted messages that arrived
                // while closed so multi-message bursts appear immediately.
                drainPendingPushAuthenticatedHandoffs(
                    activeIdentity: currentIdentity,
                    explicitOpenPeerID: openedPeerID
                )

                if let openedPeerID {
                    conversations.requestPrivateLanding()
                    clearDeliveredNotifications(forPrivatePeer: openedPeerID)
                }
            }
            return
        }

        if let target = userInfo["target"] as? String,
           target == NotificationService.nearbyTargetValue {
            appChromeModel.dismissWalkieTalkie()
            chatViewModel.endPrivateChat()
            locationChannelsModel.select(.mesh)
            appChromeModel.requestRootTab(.nearby)
            publicChatModel.requestLanding()
            dependencies.clearDeliveredNotifications([
                NotificationService.nearbyThreadID,
                NotificationService.meshMentionsThreadID
            ])
            return
        }

        // Only the app's own local notifications carry a deep link. A remote push
        // must not accept invites, add favorites or open URLs on tap.
        if !isRemote, let deepLink = userInfo["deeplink"] as? String, let url = URL(string: deepLink) {
            if url.scheme?.lowercased() == "bitchat" {
                handleOpenURL(url)
            } else {
                openExternalURL(url)
            }
        }
    }

    func presentationOptions(
        forNotificationIdentifier identifier: String,
        userInfo: [AnyHashable: Any]
    ) async -> UNNotificationPresentationOptions {
        // Suppress generic remote wake-up alerts while the app is already open
        // in the foreground (the live Nostr connection delivers the real message),
        // while still displaying explicit /v1/test-push probes.
        if (userInfo["bitchat_silent_control"] as? Bool) == true {
            return []
        }
        if (userInfo["bitchat_wakeup"] as? Bool) == true,
           (userInfo["event_id"] as? String) != "test-push" {
            return []
        }

        if identifier.hasPrefix("private-"), let peerID = PeerID(str: userInfo["peerID"] as? String) {
            if isActivelyViewingPrivatePeer(peerID) {
                return []
            }
            return [.banner, .sound]
        }

        if identifier == "network-available" {
            return publicChatModel.isViewingNearbyMesh ? [] : [.banner, .sound]
        }

        if identifier.hasPrefix("mention-") {
            if let target = userInfo["target"] as? String,
               target == NotificationService.nearbyTargetValue {
                return publicChatModel.isViewingNearbyMesh ? [] : [.banner, .sound]
            }
            if let geohash = geohashFromDeepLink(userInfo["deeplink"] as? String),
               isActivelyViewingGeohashChat(geohash) {
                return []
            }
            return [.banner, .sound]
        }

        if identifier.hasPrefix("geo-activity-"),
           let geohash = geohashFromDeepLink(userInfo["deeplink"] as? String),
           isActivelyViewingGeohashChat(geohash) {
            return []
        }

        return [.banner, .sound]
    }

    private func isActivelyViewingPrivatePeer(_ peerID: PeerID) -> Bool {
        guard let selected = conversations.selectedPrivatePeerID else { return false }
        if selected == peerID { return true }
        if !peerID.isGroup, !selected.isGroup {
            return chatViewModel.canonicalMuteKey(for: selected) == chatViewModel.canonicalMuteKey(for: peerID)
        }
        return false
    }

    private func isActivelyViewingGeohashChat(_ geohash: String) -> Bool {
        guard conversations.selectedPrivatePeerID == nil,
              let visibleGeohash = appChromeModel.visibleGeohashChat else {
            return false
        }
        return visibleGeohash.lowercased() == geohash.lowercased()
    }

    private func geohashFromDeepLink(_ deepLink: String?) -> String? {
        guard let deepLink,
              let url = URL(string: deepLink),
              url.scheme?.lowercased() == "bitchat",
              url.host?.lowercased() == "geohash" else {
            return nil
        }
        let gh = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        return gh.isEmpty ? nil : gh
    }

    private func clearSuppressedExtensionNotifications() {
        let staleIDs = PushNotificationExtensionBridge.drainSuppressedRequestIDs()
        if !staleIDs.isEmpty {
            dependencies.clearDeliveredNotificationIDs(staleIDs)
        }
        dependencies.clearDeliveredNotifications([NotificationServiceProcessor.suppressedThreadID])
    }

    private func clearDeliveredNotifications(forPrivatePeer peerID: PeerID) {
        var threads: Set<String> = [
            NotificationService.directThreadID(for: peerID.id),
            NotificationService.verificationThreadID(for: peerID),
            NotificationServiceProcessor.suppressedThreadID
        ]
        if peerID.isGroup {
            threads.insert(NotificationService.groupThreadID(for: peerID))
        } else {
            threads.insert(NotificationService.directThreadID(for: chatViewModel.canonicalMuteKey(for: peerID)))
        }
        if privateInboxModel.unreadPeerIDs.isEmpty {
            threads.insert(NotificationServiceProcessor.genericPrivateThreadID)
        }
        let staleIDs = PushNotificationExtensionBridge.drainSuppressedRequestIDs()
        if !staleIDs.isEmpty {
            dependencies.clearDeliveredNotificationIDs(staleIDs)
        }
        dependencies.clearDeliveredNotifications(threads)
    }

    @discardableResult
    private func ingestPushAuthenticatedHandoff(
        _ handoff: PushAuthenticatedHandoff,
        currentIdentity: NostrIdentity,
        preferredPeerID: PeerID? = nil,
        markAsRead: Bool
    ) -> PeerID? {
        guard handoff.isGroupMessage != true else { return nil }
        let senderHex = handoff.senderPubkeyHex.lowercased()
        let targetPeerID = preferredPeerID ?? chatViewModel.accountDMConversationKey(
            for: senderHex, fallback: PeerID(str: handoff.peerID)
        )
        chatViewModel.registerNostrKeyMapping(senderHex, for: targetPeerID)
        guard let content = handoff.decryptedContent, !content.isEmpty else {
            return targetPeerID
        }
        let createdAt = handoff.rumorTimestamp.map { Date(timeIntervalSince1970: TimeInterval($0)) } ?? Date()
        if handoff.isBitChatEmbedded == true {
            let messageID = handoff.embeddedMessageID.flatMap { $0.isEmpty ? nil : $0 }
                ?? handoff.rumorID.flatMap { $0.isEmpty ? nil : $0 }
                ?? UUID().uuidString
            return chatViewModel.ingestPushDecryptedBitChatMessage(
                messageID: messageID,
                content: content,
                senderPubkeyHex: senderHex,
                peerID: targetPeerID,
                timestamp: createdAt,
                isLegacyV2: handoff.isLegacyV2 ?? true,
                markAsRead: markAsRead
            )
        } else {
            let rumorID = handoff.rumorID.flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString
            chatViewModel.ingestPushDecryptedStandardNIP17Message(
                messageID: rumorID,
                content: content,
                senderPubkeyHex: senderHex,
                peerID: targetPeerID,
                recipientPubkeyHex: currentIdentity.publicKeyHex,
                timestamp: createdAt,
                markAsRead: markAsRead
            )
            return targetPeerID
        }
    }

    private func drainPendingPushAuthenticatedHandoffs(
        activeIdentity: NostrIdentity? = nil,
        explicitOpenPeerID: PeerID? = nil
    ) {
        guard chatViewModel.networkActivationAllowed,
              let identity = activeIdentity ?? (try? idBridge.getCurrentNostrIdentity()) else {
            return
        }
        let expectedRecipient = identity.publicKeyHex.lowercased()
        let pending = dependencies.drainPushAuthenticatedHandoffs(expectedRecipient, identity.privateKey)
        guard !pending.isEmpty else { return }

        let openPeerID = explicitOpenPeerID ?? (chatViewModel.isAppActive ? conversations.selectedPrivatePeerID : nil)
        var landedOpenPeer = false
        for handoff in pending {
            guard handoff.isGroupMessage != true else { continue }
            let senderHex = handoff.senderPubkeyHex.lowercased()
            let targetPeerID = chatViewModel.accountDMConversationKey(
                for: senderHex, fallback: PeerID(str: handoff.peerID)
            )
            let isViewingTarget: Bool = {
                guard let openPeerID else { return false }
                if openPeerID == targetPeerID { return true }
                if !openPeerID.isGroup, !targetPeerID.isGroup {
                    return chatViewModel.canonicalMuteKey(for: openPeerID) == chatViewModel.canonicalMuteKey(for: targetPeerID)
                }
                return false
            }()
            _ = ingestPushAuthenticatedHandoff(
                handoff,
                currentIdentity: identity,
                preferredPeerID: targetPeerID,
                markAsRead: isViewingTarget
            )
            if isViewingTarget {
                landedOpenPeer = true
            }
        }
        if landedOpenPeer {
            conversations.requestPrivateLanding()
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

        conversations.$selectedPrivatePeerID
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] peerID in
                guard let self, let peerID else { return }
                self.clearDeliveredNotifications(forPrivatePeer: peerID)
            }
            .store(in: &cancellables)

        locationChannelsModel.selectedChannelPublisher
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] channel in
                guard let self, case .location(let geoChannel) = channel else { return }
                self.dependencies.clearDeliveredNotifications([
                    NotificationService.geohashThreadID(for: geoChannel.geohash)
                ])
            }
            .store(in: &cancellables)

        #if os(iOS)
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

    func checkForSharedContent() {
        _ = sharedContentImportModel.refresh(destination: currentSharedContentDestination)
    }

    var currentSharedContentDestination: SharedContentDestination {
        SharedContentDestination.resolve(
            selectedPrivatePeerID: privateConversationModel.selectedPeerID,
            privateDisplayName: privateConversationModel.selectedHeaderState?.displayName,
            activeChannel: locationChannelsModel.selectedChannel
        )
    }

    func handleNostrRelayConnectionChanged(_ isConnected: Bool) {
        let becameConnected = isConnected && !lastNostrRelayConnectedState
        lastNostrRelayConnectedState = isConnected

        guard chatViewModel.networkActivationAllowed,
              started,
              becameConnected else { return }

        let isInitialConnection = !didHandleInitialNostrConnection
        didHandleInitialNostrConnection = true

        chatViewModel.ensureNostrMessageHandlingSubscribed()
        // Retry any pending/failed push gateway registration once Tor/relays
        // come online instead of waiting for the next foreground transition.
        let refreshPush = dependencies.refreshPushRegistrationIfNeeded
        Task { await refreshPush() }

        if isInitialConnection {
            // If the app launched offline (or teleported before activation
            // opened), the active geohash subscription and sampling were
            // dropped before relays came up. Ensure they are registered now
            // without disturbing an already-subscribed online launch.
            chatViewModel.ensureCurrentGeohashSubscribed()
            chatViewModel.geoChannelCoordinator?.refreshSampling()
            return
        }

        // `NostrRelayManager.disconnect()` preserves durable subscriptions and
        // replays them automatically on reconnect; only re-subscribe if absent
        // so foreground resume does not send redundant CLOSE + REQ frames.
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

    func openExternalURL(_ url: URL) {
        #if os(iOS)
        UIApplication.shared.open(url)
        #else
        NSWorkspace.shared.open(url)
        #endif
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
