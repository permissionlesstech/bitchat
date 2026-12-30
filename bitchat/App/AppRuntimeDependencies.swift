import BitFoundation
import Combine
import Foundation
import Tor
#if os(iOS)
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
    var pushHandoffStoreWaitTimeout: () -> TimeInterval = { 1.5 }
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
    /// Used only when a transport is injected; the live app reads the real marker.
    var panicRecoveryOperations: () -> PanicRecoveryOperations = { .ephemeral() }
    var activationAllowed: @MainActor @Sendable () -> Bool = { NetworkActivationService.shared.activationAllowed }
    var userTorEnabled: () -> Bool = { NetworkActivationService.shared.userTorEnabled }
    var disconnectNostrRelays: () -> Void = { NostrRelayManager.shared.disconnect() }
    var connectNostrRelays: () -> Void = { NostrRelayManager.shared.connect() }
    var recoverFailedNostrRelays: () -> Void = { NostrRelayManager.shared.recoverFailedRelays() }
    var isNostrDMRelayConnected: () -> Bool = { NostrRelayManager.shared.isDMRelayConnected }
    var hasUnconfirmedGiftWraps: () -> Bool = { NostrRelayManager.shared.hasUnconfirmedGiftWraps }
    var resetAllNostrConnections: () -> Void = { NostrRelayManager.shared.resetAllConnections() }
    var rebuildTorURLSession: () -> Void = { TorURLSession.shared.rebuild() }
    var configurePushExtensionSyncProviders: (
        _ blockedNostrPubkeys: @escaping () -> Set<String>,
        _ isFingerprintBlocked: @escaping (String) -> Bool,
        _ nostrKeyMapping: @escaping @MainActor () -> [PeerID: String],
        _ isPeerEphemeral: @escaping @MainActor (PeerID) -> Bool
    ) -> Void = { blocked, fpBlocked, keyMap, isEphemeral in
        PushWakeupService.shared.configureExtensionSyncProviders(
            blockedNostrPubkeys: blocked,
            isFingerprintBlocked: fpBlocked,
            nostrKeyMapping: keyMap,
            isPeerEphemeral: isEphemeral
        )
    }
    var configurePushEphemeralPeerIDsProvider: ((@escaping @MainActor () -> Set<PeerID>) -> Void)? = { provider in
        PushWakeupService.shared.configureEphemeralPeerIDsProvider(provider)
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
    var hasLinkedDevices: @MainActor @Sendable () -> Bool = { DeviceLinkingService.shared.hasLinkedDevices }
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
    var notificationCenter: NotificationCenter = .default
    var torAwaitReady: (_ timeout: TimeInterval) async -> Bool = { timeout in
        await TorManager.shared.awaitReady(timeout: timeout)
    }
    #if os(iOS)
    var endLocationLiveRefresh: () -> Void = { LocationStateManager.shared.endLiveRefresh(force: true) }
    #elseif os(macOS)
    var isMacApplicationActive: () -> Bool = { NSApp?.isActive ?? false }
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
    /// Limit of the whole wake. A wake that reaches it counts as failed.
    var pushWakeupBudgetSeconds: TimeInterval = 18.0
    var pushWakeupSyncDurationSeconds: TimeInterval = 6.0
    var sleepForPushWakeup: (_ duration: TimeInterval) async -> Void = { duration in
        guard duration > 0 else { return }
        try? await Task.sleep(for: .seconds(duration))
    }
    var backgroundMeshRefreshSettleSeconds: TimeInterval = TransportConfig.bleBackgroundRefreshSettleSeconds
    var sleepForBackgroundMeshRefresh: (_ duration: TimeInterval) async -> Void = { duration in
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
                ObservationToken.publisher { NetworkActivationService.shared.activationAllowed }
            },
            nostrIsConnectedPublisher: {
                ObservationToken.publisher { NostrRelayManager.shared.isConnected }
            },
            torEnforced: { TorManager.shared.torEnforced },
            torIsAutoStartAllowed: { TorManager.shared.isAutoStartAllowed() },
            performMediaMaintenance: {
                guard !TestEnvironment.isRunningTests else { return }
                Task.detached(priority: .utility) {
                    let store = BLEIncomingFileStore.shared
                    store.expireAgedMedia()
                    store.migrateFileProtectionIfNeeded()
                    _ = TorManager.removeLegacyCTorDirectories()
                    ChatViewModel.sweepStaleTemporaryFiles()
                }
            }
        )
    }

    #if DEBUG
    /// Deterministic, offline dependency set for `--ui-testing` runs.
    /// Suppresses CoreLocation, Notification Center, Tor/Arti, Nostr relays,
    /// and push registration so XCUITest never blocks on system prompts or
    /// network I/O.
    static func uiTesting(
        locationManager: LocationChannelManager? = nil
    ) -> AppRuntimeDependencies {
        let isolatedLocationManager = locationManager
            ?? LocationChannelManager(storage: TestEnvironment.appUserDefaults)
        var dependencies = AppRuntimeDependencies(
            locationManager: { isolatedLocationManager },
            boardArrivals: { Empty().eraseToAnyPublisher() },
            boardWipes: { Empty().eraseToAnyPublisher() },
            prefetchGeoRelays: {},
            attachNotificationDelegate: { _ in },
            configureVerification: { _ in },
            buildMyQRString: { _, _ in nil },
            startNetworkActivation: {},
            startGeohashPresence: {},
            activationAllowedPublisher: { Just(false).eraseToAnyPublisher() },
            nostrIsConnectedPublisher: { Just(false).eraseToAnyPublisher() },
            torEnforced: { false },
            torIsAutoStartAllowed: { false },
            performMediaMaintenance: {},
            registerNotificationCategories: {},
            requestNotificationAuthorization: {},
            shouldRequestNotificationsAtStart: { false },
            clearDeliveredNotifications: { _ in },
            clearDeliveredNotificationIDs: { _ in },
            consumePushAuthenticatedHandoff: { _, _, _ in nil },
            drainPushAuthenticatedHandoffs: { _, _ in [] },
            activationAllowed: { false },
            userTorEnabled: { true },
            disconnectNostrRelays: {},
            connectNostrRelays: {},
            recoverFailedNostrRelays: {},
            isNostrDMRelayConnected: { false },
            hasUnconfirmedGiftWraps: { false },
            resetAllNostrConnections: {},
            rebuildTorURLSession: {},
            configurePushExtensionSyncProviders: { _, _, _, _ in },
            configurePushEphemeralPeerIDsProvider: nil,
            refreshPushRegistrationIfNeeded: {},
            addCrewInviteFavorite: { _, _, _ in },
            hasLinkedDevices: { false },
            syncPendingCashuWithMints: {},
            performPushBackgroundWakeFetch: { _, _ in .noData },
            torIsReady: { false },
            torIsReadyOrStarting: { false },
            setTorAppForeground: { _ in },
            torGoDormantOnBackground: {},
            torEnsureRunningOnForeground: {},
            torAwaitReady: { _ in false },
            isApplicationBackgrounded: { false },
            isPushWakeupEnabled: { false }
        )
        #if os(iOS)
        dependencies.endLocationLiveRefresh = {}
        #endif
        return dependencies
    }
    #endif
}
