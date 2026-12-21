import Foundation
import SwiftUI

/// Service singletons composed once at the app root so primary views and
/// sheets receive explicit dependencies instead of binding `.shared` directly.
@MainActor
struct AppViewServices: Equatable {
    let bridgeService: BridgeService
    /// The wallet that the caller passed in, or nil for the shared one. Building
    /// this struct must not create the shared wallet: that reads the Keychain
    /// and opens the wallet file, and `AppRuntime` builds it on every launch.
    let injectedCashuWalletStore: CashuWalletStore?
    let triBandRadioCoordinator: TriBandRadioCoordinator
    let crewRadarStore: CrewRadarStore
    let locationStateManager: LocationStateManager
    let networkActivationService: NetworkActivationService
    let pttPreferences: PTTPreferences
    let pushWakeupService: PushWakeupService
    #if os(iOS)
    let systemPTTChannelManager: SystemPTTChannelManager
    #endif

    #if os(iOS)
    init(
        bridgeService: BridgeService = .shared,
        cashuWalletStore: CashuWalletStore? = nil,
        triBandRadioCoordinator: TriBandRadioCoordinator = .shared,
        crewRadarStore: CrewRadarStore = .shared,
        locationStateManager: LocationStateManager = .shared,
        networkActivationService: NetworkActivationService = .shared,
        pttPreferences: PTTPreferences = .shared,
        pushWakeupService: PushWakeupService = .shared,
        systemPTTChannelManager: SystemPTTChannelManager = .shared
    ) {
        self.bridgeService = bridgeService
        self.injectedCashuWalletStore = cashuWalletStore
        self.triBandRadioCoordinator = triBandRadioCoordinator
        self.crewRadarStore = crewRadarStore
        self.locationStateManager = locationStateManager
        self.networkActivationService = networkActivationService
        self.pttPreferences = pttPreferences
        self.pushWakeupService = pushWakeupService
        self.systemPTTChannelManager = systemPTTChannelManager
    }
    #else
    init(
        bridgeService: BridgeService = .shared,
        cashuWalletStore: CashuWalletStore? = nil,
        triBandRadioCoordinator: TriBandRadioCoordinator = .shared,
        crewRadarStore: CrewRadarStore = .shared,
        locationStateManager: LocationStateManager = .shared,
        networkActivationService: NetworkActivationService = .shared,
        pttPreferences: PTTPreferences = .shared,
        pushWakeupService: PushWakeupService = .shared
    ) {
        self.bridgeService = bridgeService
        self.injectedCashuWalletStore = cashuWalletStore
        self.triBandRadioCoordinator = triBandRadioCoordinator
        self.crewRadarStore = crewRadarStore
        self.locationStateManager = locationStateManager
        self.networkActivationService = networkActivationService
        self.pttPreferences = pttPreferences
        self.pushWakeupService = pushWakeupService
    }
    #endif

    static var live: AppViewServices { AppViewServices() }

    var cashuWalletStore: CashuWalletStore { injectedCashuWalletStore ?? .shared }

    nonisolated static func == (lhs: AppViewServices, rhs: AppViewServices) -> Bool {
        let sharedMatch = lhs.bridgeService === rhs.bridgeService
            && lhs.injectedCashuWalletStore === rhs.injectedCashuWalletStore
            && lhs.triBandRadioCoordinator === rhs.triBandRadioCoordinator
            && lhs.crewRadarStore === rhs.crewRadarStore
            && lhs.locationStateManager === rhs.locationStateManager
            && lhs.networkActivationService === rhs.networkActivationService
            && lhs.pttPreferences === rhs.pttPreferences
            && lhs.pushWakeupService === rhs.pushWakeupService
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
}

private struct AppEnvironmentModelsKey: EnvironmentKey {
    static let defaultValue: AppEnvironmentModels? = nil
}

private struct ComposerDraftModelKey: EnvironmentKey {
    static let defaultValue: ComposerDraftModel? = nil
}

extension EnvironmentValues {
    var appEnvironmentModels: AppEnvironmentModels? {
        get { self[AppEnvironmentModelsKey.self] }
        set { self[AppEnvironmentModelsKey.self] = newValue }
    }

    var composerDraftModel: ComposerDraftModel? {
        get { self[ComposerDraftModelKey.self] }
        set { self[ComposerDraftModelKey.self] = newValue }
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
