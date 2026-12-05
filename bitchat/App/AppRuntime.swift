import BitFoundation
import Combine
import Foundation
import Observation
import SwiftUI
import Tor
import UserNotifications
#if os(iOS)
import BackgroundTasks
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
    var consumePushAuthenticatedHandoff: (_ id: String, _ expectedRecipientPubkeyHex: String, _ nostrPrivateKey: Data) -> PushAuthenticatedHandoff? = { id, expectedRecipient, nostrPrivateKey in
        PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
            id: id,
            expectedRecipientPubkeyHex: expectedRecipient,
            nostrPrivateKey: nostrPrivateKey
        )
    }
    var activationAllowed: () -> Bool = { NetworkActivationService.shared.activationAllowed }
    var userTorEnabled: () -> Bool = { NetworkActivationService.shared.userTorEnabled }
    var disconnectNostrRelays: () -> Void = { NostrRelayManager.shared.disconnect() }
    #if os(iOS)
    var connectNostrRelays: () -> Void = { NostrRelayManager.shared.connect() }
    var recoverFailedNostrRelays: () -> Void = { NostrRelayManager.shared.recoverFailedRelays() }
    var isNostrDMRelayConnected: () -> Bool = { NostrRelayManager.shared.isDMRelayConnected }
    #endif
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
        await CashuWalletStore.shared.syncPendingWithMints()
    }
    #if os(iOS)
    var performPushBackgroundWakeFetch: (_ budgetSeconds: TimeInterval, _ work: @escaping @MainActor @Sendable () async -> Int) async -> PushWakeupFetchOutcome = { budget, work in
        await PushWakeupService.shared.performBackgroundWakeFetch(budgetSeconds: budget, fetchAction: work)
    }
    #endif
    #if os(iOS)
    var torIsReady: () -> Bool = { TorManager.shared.isReady }
    var torIsReadyOrStarting: () -> Bool = { TorManager.shared.isReadyOrStarting }
    var setTorAppForeground: (Bool) -> Void = { TorManager.shared.setAppForeground($0) }
    #endif
    var torGoDormantOnBackground: () -> Void = { TorManager.shared.goDormantOnBackground() }
    var torEnsureRunningOnForeground: () -> Void = { TorManager.shared.ensureRunningOnForeground() }
    var torAwaitReady: (_ timeout: TimeInterval) async -> Bool = { timeout in
        await TorManager.shared.awaitReady(timeout: timeout)
    }
    #if os(iOS)
    var endLocationLiveRefresh: () -> Void = { LocationStateManager.shared.endLiveRefresh(force: true) }
    #endif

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
    private var cancellables = Set<AnyCancellable>()
    private var started = false
    private var lastNostrRelayConnectedState = false
    private var didHandleInitialNostrConnection = false

    #if os(iOS)
    private var didEnterBackground = false
    private var isInBackgroundPhase = false
    #endif
    private var foregroundTorReconnectTask: Task<Void, Never>?

    init(
        keychain: KeychainManagerProtocol = KeychainManager.makeDefault(),
        idBridge: NostrIdentityBridge = .shared,
        sharedContentStore: SharedContentStore? = nil,
        dependencies: AppRuntimeDependencies? = nil,
        transport: Transport? = nil,
        userDefaults: UserDefaults = .standard
    ) {
        if !TestEnvironment.isRunningTests {
            PrivacyModeSettings.migrateLegacyInstallIfNeeded()
            if PrivacyModeSettings.currentMode() == .stealth {
                NotificationService.shared.clearNearbyNotificationsForStealth()
            }
            ChatViewModelBootstrapper.deleteRetiredMeshSightingsData(from: .standard)
        }
        let dependencies = dependencies ?? .live()
        self.idBridge = idBridge
        self.dependencies = dependencies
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
                locationManager: locationManager
            )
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
        if chatViewModel.networkActivationAllowed {
            dependencies.prefetchGeoRelays()
        }
        bindRuntimeObservers()
        dependencies.attachNotificationDelegate(self)
        dependencies.registerNotificationCategories()
    }

    func start() {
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
        announceInitialTorStatusIfNeeded()
        dependencies.startGeohashPresence()
        checkForSharedContent()
        dependencies.performMediaMaintenance()
        let refreshPush = dependencies.refreshPushRegistrationIfNeeded
        Task { await refreshPush() }
    }

    private func acceptCrewInvite(_ crewInvite: CrewInvite) {
        // Like an invite link, a crew link does not replace a stored npub.
        guard !chatViewModel.storedNostrPubkeyDiffers(
            forNoiseKey: crewInvite.inviterNoisePublicKey,
            from: crewInvite.inviterNostrNpub
        ) else {
            return
        }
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
    }

    func handleOpenURL(_ url: URL) {
        if url.scheme == "bitchat", url.host == "share" {
            checkForSharedContent()
            return
        }
        if let invite = FriendInvite.parse(url: url) {
            // Stored npubs are compared only after their stores finished loading.
            chatViewModel.runAfterNostrBindingStoresLoad { [weak self] in
                _ = self?.chatViewModel.acceptFriendInvite(invite)
            }
            return
        }
        if let crewInvite = CrewInvite.parse(url: url) {
            chatViewModel.runAfterNostrBindingStoresLoad { [weak self] in
                self?.acceptCrewInvite(crewInvite)
            }
            return
        }
        if url.scheme?.lowercased() == "bitchat",
           url.host?.lowercased() == "geohash" {
            let geohash = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            if Geohash.isValidGeohash(geohash) {
                appChromeModel.dismissWalkieTalkie()
                chatViewModel.endPrivateChat()
                locationChannelsModel.teleport(to: geohash)
                dependencies.clearDeliveredNotifications([NotificationService.geohashThreadID(for: geohash)])
            }
        }
    }

    func handleDidBecomeActiveNotification() {
        guard chatViewModel.networkActivationAllowed else { return }
        chatViewModel.handleDidBecomeActive()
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
        handleDidBecomeActiveNotification()
    }
    #endif

    #if os(iOS)
    /// Executes a privacy-preserving silent push wake-up fetch: briefly wakes
    /// Nostr DM relays, lets inbound kind-1059 envelopes decrypt & post local
    /// notifications, flushes encrypted history, and disconnects cleanly.
    func handleSilentPushWakeup(userInfo _: [AnyHashable: Any]) async -> PushWakeupFetchOutcome {
        let connectRelays = dependencies.connectNostrRelays
        let disconnectRelays = dependencies.disconnectNostrRelays
        return await dependencies.performPushBackgroundWakeFetch(18.0) { [weak self] in
            guard let self else { return 0 }
            // Ensure background relay connections are permitted while Tor wakes
            // cleanly during a silent-push / BGAppRefresh window, then restore
            // background dormancy on exit only if the app is genuinely
            // backgrounded (never merely `.inactive`, e.g. Control Center).
            let shouldManageBackgroundLifecycle = self.isInBackgroundPhase || !self.started
            var temporarilyEnabledTorForeground = false
            if shouldManageBackgroundLifecycle && self.dependencies.torEnforced() && self.dependencies.torIsAutoStartAllowed() {
                temporarilyEnabledTorForeground = true
                self.dependencies.setTorAppForeground(true)
                self.dependencies.torEnsureRunningOnForeground()
                _ = await self.dependencies.torAwaitReady(6.0)
            }
            defer {
                if self.isInBackgroundPhase || !self.started {
                    disconnectRelays()
                    if temporarilyEnabledTorForeground {
                        self.dependencies.setTorAppForeground(false)
                        self.dependencies.torGoDormantOnBackground()
                    }
                    // Ensure the next foreground `.active` transition always
                    // restarts Tor and reconnects relays, even after a cold
                    // background launch where `.background` never fired.
                    self.didEnterBackground = true
                }
            }

            await self.chatViewModel.deduplicationService.waitForPersistedNostrEventsLoaded()
            let beforeMessageCount = self.chatViewModel.privateChats.values.reduce(0) { $0 + $1.count }
            connectRelays()
            self.chatViewModel.nostrCoordinator.subscriptions.ensureNostrMessageHandlingSubscribed()
            try? await Task.sleep(for: .seconds(6))
            self.chatViewModel.flushPersistedPrivateHistorySynchronously()
            let afterMessageCount = self.chatViewModel.privateChats.values.reduce(0) { $0 + $1.count }
            return max(0, afterMessageCount - beforeMessageCount)
        }
    }

    func handleBackgroundRefreshTask(_ task: BGAppRefreshTask) async {
        scheduleBackgroundRefreshIfNeeded()
        let outcome = await handleSilentPushWakeup(userInfo: [:])
        task.setTaskCompleted(success: outcome != .failed)
    }

    func scheduleBackgroundRefreshIfNeeded() {
        guard PushWakeupSettings.isEnabled(),
              PrivacyModeSettings.mode != .stealth else {
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: PushWakeupSettings.bgRefreshTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
    #endif

    #if os(iOS)
    func handleScenePhaseChange(_ newPhase: ScenePhase) {
        switch newPhase {
        case .background:
            isInBackgroundPhase = true
            foregroundTorReconnectTask?.cancel()
            foregroundTorReconnectTask = nil
            chatViewModel.flushPersistedPrivateHistorySynchronously()
            if !PrivacyModeSettings.persistPrivateHistory {
                BlossomMediaService.clearEncryptedRemoteMediaCache()
            }
            chatViewModel.setAppActive(false)
            dependencies.setTorAppForeground(false)
            dependencies.torGoDormantOnBackground()
            dependencies.endLocationLiveRefresh()
            chatViewModel.endGeohashSampling()
            dependencies.disconnectNostrRelays()
            scheduleBackgroundRefreshIfNeeded()
            didEnterBackground = true

        case .active:
            isInBackgroundPhase = false
            chatViewModel.setAppActive(true)
            // Always restore foreground state and BLE mesh before checking the
            // internet activation gate: returning from background while offline
            // must never trap `TorManager.isAppForeground == false` or leave
            // offline BLE mesh stopped.
            dependencies.setTorAppForeground(true)
            chatViewModel.meshService.startServices()
            let wasInBackground = didEnterBackground
            didEnterBackground = false
            guard chatViewModel.networkActivationAllowed else { return }

            let activationAllowed = dependencies.activationAllowed()
            let userTorEnabled = dependencies.userTorEnabled()
            let torAutoStartAllowed = dependencies.torIsAutoStartAllowed()
            let needsDormantTorRecovery = !wasInBackground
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

            foregroundTorReconnectTask?.cancel()
            foregroundTorReconnectTask = nil

            switch reconnectAction {
            case .none:
                if activationAllowed,
                   !dependencies.isNostrDMRelayConnected(),
                   (!userTorEnabled || dependencies.torIsReady()) {
                    dependencies.recoverFailedNostrRelays()
                    dependencies.connectNostrRelays()
                }
            case .reconnectDirect:
                dependencies.rebuildTorURLSession()
                dependencies.resetAllNostrConnections()
            case .awaitTorAndReconnect:
                dependencies.rebuildTorURLSession()
                if !dependencies.torIsReady() {
                    dependencies.torEnsureRunningOnForeground()
                }
                foregroundTorReconnectTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    let ready = await self.dependencies.torAwaitReady(TorManager.defaultBootstrapTimeout)
                    guard !Task.isCancelled,
                          ready,
                          !self.didEnterBackground,
                          self.chatViewModel.networkActivationAllowed,
                          self.dependencies.activationAllowed(),
                          self.dependencies.userTorEnabled() else { return }
                    self.foregroundTorReconnectTask = nil
                    self.dependencies.resetAllNostrConnections()
                }
            }

            chatViewModel.pruneAllExpiredPrivateMessages()
            chatViewModel.handleDidBecomeActive()
            chatViewModel.messageRouter.retryUnconfirmedNostrMessages()
            chatViewModel.groupCoordinator.flushPendingNostrDeliveries()
            chatViewModel.privateConversationCoordinator.flushPendingGeohashDMs()
            checkForSharedContent()

        case .inactive:
            chatViewModel.setAppActive(false)

        @unknown default:
            break
        }
    }
    #elseif os(macOS)
    func handleMacSystemWake() {
        guard chatViewModel.networkActivationAllowed,
              dependencies.activationAllowed() else { return }
        foregroundTorReconnectTask?.cancel()
        foregroundTorReconnectTask = nil
        dependencies.disconnectNostrRelays()
        if dependencies.userTorEnabled() && dependencies.torIsAutoStartAllowed() {
            dependencies.rebuildTorURLSession()
            dependencies.torGoDormantOnBackground()
            dependencies.torEnsureRunningOnForeground()
            foregroundTorReconnectTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let ready = await self.dependencies.torAwaitReady(TorManager.defaultBootstrapTimeout)
                guard !Task.isCancelled,
                      ready,
                      self.chatViewModel.networkActivationAllowed,
                      self.dependencies.activationAllowed(),
                      self.dependencies.userTorEnabled() else { return }
                self.foregroundTorReconnectTask = nil
                self.dependencies.resetAllNostrConnections()
            }
        } else {
            dependencies.rebuildTorURLSession()
            dependencies.resetAllNostrConnections()
        }
    }
    #endif

    func applicationWillTerminate() {
        foregroundTorReconnectTask?.cancel()
        foregroundTorReconnectTask = nil
        chatViewModel.flushPersistedPrivateHistorySynchronously()
        chatViewModel.applicationWillTerminate()
    }

    func handleNotificationResponse(
        identifier: String,
        actionIdentifier: String = UNNotificationDefaultActionIdentifier,
        userInfo: [AnyHashable: Any]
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
            clearDeliveredNotifications(forPrivatePeer: peerID)
            return
        }

        if (userInfo["bitchat_wakeup"] as? Bool) == true || userInfo["bitchat_handoff_id"] != nil {
            appChromeModel.dismissWalkieTalkie()
            appChromeModel.requestRootTab(.chats)
            if let handoffID = userInfo["bitchat_handoff_id"] as? String,
               let currentIdentity = try? idBridge.getCurrentNostrIdentity(),
               let handoff = dependencies.consumePushAuthenticatedHandoff(
                   handoffID,
                   currentIdentity.publicKeyHex.lowercased(),
                   currentIdentity.privateKey
               ) {
                let senderHex = handoff.senderPubkeyHex.lowercased()
                let targetPeerID = chatViewModel.accountDMConversationKey(
                    for: senderHex, fallback: PeerID(str: handoff.peerID)
                )
                chatViewModel.registerNostrKeyMapping(senderHex, for: targetPeerID)
                chatViewModel.startPrivateChat(with: targetPeerID)
                if let content = handoff.decryptedContent, !content.isEmpty {
                    let rumorID = handoff.rumorID ?? UUID().uuidString
                    let createdAt = handoff.rumorTimestamp.map { Date(timeIntervalSince1970: TimeInterval($0)) } ?? Date()
                    chatViewModel.ingestPushDecryptedStandardNIP17Message(
                        messageID: rumorID,
                        content: content,
                        senderPubkeyHex: senderHex,
                        peerID: targetPeerID,
                        timestamp: createdAt
                    )
                }
                clearDeliveredNotifications(forPrivatePeer: targetPeerID)
            }
            return
        }

        if let target = userInfo["target"] as? String,
           target == NotificationService.nearbyTargetValue {
            appChromeModel.dismissWalkieTalkie()
            chatViewModel.endPrivateChat()
            locationChannelsModel.select(.mesh)
            appChromeModel.requestRootTab(.nearby)
            dependencies.clearDeliveredNotifications([
                NotificationService.nearbyThreadID,
                NotificationService.meshMentionsThreadID
            ])
            return
        }

        if let deepLink = userInfo["deeplink"] as? String, let url = URL(string: deepLink) {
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

    private func clearDeliveredNotifications(forPrivatePeer peerID: PeerID) {
        var threads: Set<String> = [
            NotificationService.directThreadID(for: peerID.id),
            NotificationService.verificationThreadID(for: peerID)
        ]
        if peerID.isGroup {
            threads.insert(NotificationService.groupThreadID(for: peerID))
        } else {
            threads.insert(NotificationService.directThreadID(for: chatViewModel.canonicalMuteKey(for: peerID)))
        }
        dependencies.clearDeliveredNotifications(threads)
    }
}

private extension AppRuntime {
    func bindRuntimeObservers() {
        dependencies.activationAllowedPublisher()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] allowed in
                guard allowed, let self, self.chatViewModel.networkActivationAllowed else { return }
                self.dependencies.prefetchGeoRelays()
                // Recover any active location channel or DM inbox subscription
                // whose subscribe() was dropped while offline or before default
                // relays were permitted.
                self.chatViewModel.ensureNostrMessageHandlingSubscribed()
                self.chatViewModel.ensureCurrentGeohashSubscribed()
            }
            .store(in: &cancellables)

        dependencies.nostrIsConnectedPublisher()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isConnected in
                self?.handleNostrRelayConnectionChanged(isConnected)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .TorWillRestart)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard self?.chatViewModel.networkActivationAllowed == true
                else { return }
                self?.chatViewModel.handleTorWillRestart()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .TorDidBecomeReady)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard self?.chatViewModel.networkActivationAllowed == true
                else { return }
                self?.chatViewModel.handleTorDidBecomeReady()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .TorWillStart)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard self?.chatViewModel.networkActivationAllowed == true
                else { return }
                self?.chatViewModel.handleTorWillStart()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .TorBootstrapDidStall)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard self?.chatViewModel.networkActivationAllowed == true
                else { return }
                self?.chatViewModel.handleTorBootstrapDidStall()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .TorUserPreferenceChanged)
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

    func announceInitialTorStatusIfNeeded() {
        if dependencies.torEnforced() &&
            dependencies.userTorEnabled() &&
            !chatViewModel.torStatusAnnounced &&
            dependencies.torIsAutoStartAllowed() {
            chatViewModel.torStatusAnnounced = true
            chatViewModel.addGeohashOnlySystemMessage(
                String(localized: "system.tor.starting", comment: "System message when Tor is starting")
            )
        } else if !dependencies.torEnforced() && !chatViewModel.torStatusAnnounced {
            chatViewModel.torStatusAnnounced = true
            chatViewModel.addGeohashOnlySystemMessage(
                String(localized: "system.tor.dev_bypass", comment: "System message when Tor bypass is enabled in development")
            )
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
