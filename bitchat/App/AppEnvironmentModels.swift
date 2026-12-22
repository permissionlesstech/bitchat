import Foundation
import SwiftUI
import Tor

/// Service singletons composed once at the app root so primary views and
/// sheets receive explicit dependencies instead of binding `.shared` directly.
@MainActor
struct AppViewServices: Equatable {
    let boardStore: BoardStore
    let blossomMediaService: BlossomMediaService
    let bridgeService: BridgeService
    let cashuWalletStore: CashuWalletStore
    let triBandRadioCoordinator: TriBandRadioCoordinator
    let crewRadarStore: CrewRadarStore
    let favoritesPersistenceService: FavoritesPersistenceService
    let geohashChatActivityTracker: GeohashChatActivityTracker
    let homeFeedManager: HomeFeedManager
    let localWebOfTrustService: LocalWebOfTrustService
    let locationNotesPool: LocationNotesPool
    let locationStateManager: LocationStateManager
    let networkActivationService: NetworkActivationService
    let nostrFollowsStore: NostrFollowsStore
    let nostrIdentityBridge: NostrIdentityBridge
    let nostrProfileStore: NostrProfileStore
    let notificationService: NotificationService
    let pttPreferences: PTTPreferences
    let pushWakeupService: PushWakeupService
    let torManager: TorManager
    #if os(iOS)
    let systemPTTChannelManager: SystemPTTChannelManager
    #endif

    #if os(iOS)
    init(
        boardStore: BoardStore = .shared,
        blossomMediaService: BlossomMediaService = .shared,
        bridgeService: BridgeService = .shared,
        cashuWalletStore: CashuWalletStore = .shared,
        triBandRadioCoordinator: TriBandRadioCoordinator = .shared,
        crewRadarStore: CrewRadarStore = .shared,
        favoritesPersistenceService: FavoritesPersistenceService = .shared,
        geohashChatActivityTracker: GeohashChatActivityTracker = .shared,
        homeFeedManager: HomeFeedManager = .shared,
        localWebOfTrustService: LocalWebOfTrustService = .shared,
        locationNotesPool: LocationNotesPool = .shared,
        locationStateManager: LocationStateManager = .shared,
        networkActivationService: NetworkActivationService = .shared,
        nostrFollowsStore: NostrFollowsStore = .shared,
        nostrIdentityBridge: NostrIdentityBridge = .shared,
        nostrProfileStore: NostrProfileStore = .shared,
        notificationService: NotificationService = .shared,
        pttPreferences: PTTPreferences = .shared,
        pushWakeupService: PushWakeupService = .shared,
        torManager: TorManager = .shared,
        systemPTTChannelManager: SystemPTTChannelManager = .shared
    ) {
        self.boardStore = boardStore
        self.blossomMediaService = blossomMediaService
        self.bridgeService = bridgeService
        self.cashuWalletStore = cashuWalletStore
        self.triBandRadioCoordinator = triBandRadioCoordinator
        self.crewRadarStore = crewRadarStore
        self.favoritesPersistenceService = favoritesPersistenceService
        self.geohashChatActivityTracker = geohashChatActivityTracker
        self.homeFeedManager = homeFeedManager
        self.localWebOfTrustService = localWebOfTrustService
        self.locationNotesPool = locationNotesPool
        self.locationStateManager = locationStateManager
        self.networkActivationService = networkActivationService
        self.nostrFollowsStore = nostrFollowsStore
        self.nostrIdentityBridge = nostrIdentityBridge
        self.nostrProfileStore = nostrProfileStore
        self.notificationService = notificationService
        self.pttPreferences = pttPreferences
        self.pushWakeupService = pushWakeupService
        self.torManager = torManager
        self.systemPTTChannelManager = systemPTTChannelManager
    }
    #else
    init(
        boardStore: BoardStore = .shared,
        blossomMediaService: BlossomMediaService = .shared,
        bridgeService: BridgeService = .shared,
        cashuWalletStore: CashuWalletStore = .shared,
        triBandRadioCoordinator: TriBandRadioCoordinator = .shared,
        crewRadarStore: CrewRadarStore = .shared,
        favoritesPersistenceService: FavoritesPersistenceService = .shared,
        geohashChatActivityTracker: GeohashChatActivityTracker = .shared,
        homeFeedManager: HomeFeedManager = .shared,
        localWebOfTrustService: LocalWebOfTrustService = .shared,
        locationNotesPool: LocationNotesPool = .shared,
        locationStateManager: LocationStateManager = .shared,
        networkActivationService: NetworkActivationService = .shared,
        nostrFollowsStore: NostrFollowsStore = .shared,
        nostrIdentityBridge: NostrIdentityBridge = .shared,
        nostrProfileStore: NostrProfileStore = .shared,
        notificationService: NotificationService = .shared,
        pttPreferences: PTTPreferences = .shared,
        pushWakeupService: PushWakeupService = .shared,
        torManager: TorManager = .shared
    ) {
        self.boardStore = boardStore
        self.blossomMediaService = blossomMediaService
        self.bridgeService = bridgeService
        self.cashuWalletStore = cashuWalletStore
        self.triBandRadioCoordinator = triBandRadioCoordinator
        self.crewRadarStore = crewRadarStore
        self.favoritesPersistenceService = favoritesPersistenceService
        self.geohashChatActivityTracker = geohashChatActivityTracker
        self.homeFeedManager = homeFeedManager
        self.localWebOfTrustService = localWebOfTrustService
        self.locationNotesPool = locationNotesPool
        self.locationStateManager = locationStateManager
        self.networkActivationService = networkActivationService
        self.nostrFollowsStore = nostrFollowsStore
        self.nostrIdentityBridge = nostrIdentityBridge
        self.nostrProfileStore = nostrProfileStore
        self.notificationService = notificationService
        self.pttPreferences = pttPreferences
        self.pushWakeupService = pushWakeupService
        self.torManager = torManager
    }
    #endif

    static var live: AppViewServices { AppViewServices() }

    nonisolated static func == (lhs: AppViewServices, rhs: AppViewServices) -> Bool {
        let sharedMatch = lhs.boardStore === rhs.boardStore
            && lhs.blossomMediaService === rhs.blossomMediaService
            && lhs.bridgeService === rhs.bridgeService
            && lhs.cashuWalletStore === rhs.cashuWalletStore
            && lhs.triBandRadioCoordinator === rhs.triBandRadioCoordinator
            && lhs.crewRadarStore === rhs.crewRadarStore
            && lhs.favoritesPersistenceService === rhs.favoritesPersistenceService
            && lhs.geohashChatActivityTracker === rhs.geohashChatActivityTracker
            && lhs.homeFeedManager === rhs.homeFeedManager
            && lhs.localWebOfTrustService === rhs.localWebOfTrustService
            && lhs.locationNotesPool === rhs.locationNotesPool
            && lhs.locationStateManager === rhs.locationStateManager
            && lhs.networkActivationService === rhs.networkActivationService
            && lhs.nostrFollowsStore === rhs.nostrFollowsStore
            && lhs.nostrIdentityBridge === rhs.nostrIdentityBridge
            && lhs.nostrProfileStore === rhs.nostrProfileStore
            && lhs.notificationService === rhs.notificationService
            && lhs.pttPreferences === rhs.pttPreferences
            && lhs.pushWakeupService === rhs.pushWakeupService
            && lhs.torManager === rhs.torManager
        #if os(iOS)
        return sharedMatch
            && lhs.systemPTTChannelManager === rhs.systemPTTChannelManager
        #else
        return sharedMatch
        #endif
    }
}

/// Non-observing bundle of feature models injected once at the app root.
///
/// Views that only need to forward models into `.sheet` presentations (#1558)
/// or invoke methods inside action closures read `@Environment(\.appEnvironmentModels)`
/// instead of declaring unused `@EnvironmentObject` subscriptions that would
/// invalidate their `body` on unrelated model publishes.
@MainActor
struct AppEnvironmentModels: Equatable {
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
    let viewServices: AppViewServices

    init(
        publicChatModel: PublicChatModel,
        privateInboxModel: PrivateInboxModel,
        privateConversationModel: PrivateConversationModel,
        verificationModel: VerificationModel,
        conversationUIModel: ConversationUIModel,
        composerAutocompleteModel: ComposerAutocompleteModel,
        locationChannelsModel: LocationChannelsModel,
        peerListModel: PeerListModel,
        appChromeModel: AppChromeModel,
        boardAlertsModel: BoardAlertsModel,
        sharedContentImportModel: SharedContentImportModel,
        viewServices: AppViewServices? = nil
    ) {
        self.publicChatModel = publicChatModel
        self.privateInboxModel = privateInboxModel
        self.privateConversationModel = privateConversationModel
        self.verificationModel = verificationModel
        self.conversationUIModel = conversationUIModel
        self.composerAutocompleteModel = composerAutocompleteModel
        self.locationChannelsModel = locationChannelsModel
        self.peerListModel = peerListModel
        self.appChromeModel = appChromeModel
        self.boardAlertsModel = boardAlertsModel
        self.sharedContentImportModel = sharedContentImportModel
        self.viewServices = viewServices ?? .live
    }

    nonisolated static func == (lhs: AppEnvironmentModels, rhs: AppEnvironmentModels) -> Bool {
        lhs.publicChatModel === rhs.publicChatModel
            && lhs.privateInboxModel === rhs.privateInboxModel
            && lhs.privateConversationModel === rhs.privateConversationModel
            && lhs.verificationModel === rhs.verificationModel
            && lhs.conversationUIModel === rhs.conversationUIModel
            && lhs.composerAutocompleteModel === rhs.composerAutocompleteModel
            && lhs.locationChannelsModel === rhs.locationChannelsModel
            && lhs.peerListModel === rhs.peerListModel
            && lhs.appChromeModel === rhs.appChromeModel
            && lhs.boardAlertsModel === rhs.boardAlertsModel
            && lhs.sharedContentImportModel === rhs.sharedContentImportModel
            && lhs.viewServices == rhs.viewServices
    }

    /// Routes an in-app `bitchat://geohash/<gh>` link tap to the Place room,
    /// closing any active DM or Walkie-Talkie overlay and landing at the newest
    /// messages even when `selectedChannel` already matches the target geohash.
    func openInAppGeohashURL(_ url: URL) {
        guard !appChromeModel.panicWipeBlocked,
              url.scheme?.lowercased() == "bitchat",
              url.host?.lowercased() == "geohash" else {
            return
        }
        let geohash = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let channel = locationChannelsModel.openLocationChannel(for: geohash) else {
            return
        }
        appChromeModel.dismissWalkieTalkie()
        privateConversationModel.endConversation()
        appChromeModel.clearFingerprint()
        appChromeModel.requestPlaceChatMode(for: channel)
        publicChatModel.requestLanding()
    }
}

extension EnvironmentValues {
    @Entry var appEnvironmentModels: AppEnvironmentModels?
    @Entry private var appViewServicesStorage: AppViewServices?
    @Entry var composerDraftModel: ComposerDraftModel?

    @MainActor
    var appViewServices: AppViewServices {
        get { appViewServicesStorage ?? .live }
        set { appViewServicesStorage = newValue }
    }
}

extension Optional where Wrapped == AppEnvironmentModels {
    /// Unwraps the non-observing environment bundle, flagging missing
    /// `.installAppEnvironment(_:)` wiring in debug builds outside previews.
    func require(
        _ context: StaticString,
        file: StaticString = #fileID,
        line: UInt = #line
    ) -> AppEnvironmentModels? {
        if let self {
            return self
        }
        #if DEBUG
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" {
            assertionFailure(
                "Missing AppEnvironmentModels in \(context); install via .installAppEnvironment(_:)",
                file: file,
                line: line
            )
        }
        #endif
        return nil
    }
}

extension View {
    func installAppEnvironment(_ models: AppEnvironmentModels) -> some View {
        self
            .environment(\.appEnvironmentModels, models)
            .environment(\.appViewServices, models.viewServices)
            .environment(models.publicChatModel)
            .environment(models.privateInboxModel)
            .environment(models.privateConversationModel)
            .environment(models.verificationModel)
            .environment(models.conversationUIModel)
            .environment(models.composerAutocompleteModel)
            .environment(models.locationChannelsModel)
            .environment(models.peerListModel)
            .environment(models.appChromeModel)
            .environment(models.boardAlertsModel)
            .environment(models.sharedContentImportModel)
    }
}
