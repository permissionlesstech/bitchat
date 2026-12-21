import Foundation
import BitLogger
import Combine
import Tor

@MainActor
protocol NetworkActivationTorControlling: AnyObject {
    func setAutoStartAllowed(_ allowed: Bool)
    func startIfNeeded()
    func shutdownCompletely()
    func handleNetworkPathChange(interfaceChanged: Bool)
}

extension NetworkActivationTorControlling {
    func handleNetworkPathChange(interfaceChanged _: Bool) {}
}

@MainActor
protocol NetworkActivationRelayControlling: AnyObject {
    func connect()
    func disconnect()
    /// Closes sockets and drops session-scoped relay intent without firing
    /// pre-wipe EOSE or confirmed-send callbacks during panic teardown.
    func resetForPanicWipe()
    /// Reconnects after the network gate reopens (e.g. offline → online),
    /// clearing transient DNS/backoff failures accumulated during the outage.
    func resetForNetworkRecovery()
    /// Retries only disconnected/failed relays after an in-place interface
    /// switch or brief blip without tearing down already-healthy sockets.
    func recoverFailedRelays()
}

protocol NetworkActivationProxyControlling: AnyObject {
    func setProxyMode(useTor: Bool)
    func rebuild()
}

extension TorManager: NetworkActivationTorControlling {}
extension NostrRelayManager: NetworkActivationRelayControlling {}
extension TorURLSession: NetworkActivationProxyControlling {}

/// Coordinates when the app is allowed to start Tor and connect to Nostr relays.
/// Policy: permit start when (location permissions are authorized OR there
/// exists at least one mutual favorite) AND the device has a usable network
/// path. When there is provably no network at all we do not bootstrap Tor or
/// spin relay reconnects — that only wastes battery on a mesh-only/offline
/// device. BLE mesh is entirely independent of this gate.
@MainActor
final class NetworkActivationService: ObservableObject {
    static let shared = NetworkActivationService()

    @Published private(set) var activationAllowed: Bool = false
    @Published private(set) var userTorEnabled: Bool = true
    /// Coarse, debounced network reachability. `false` only when the OS reports
    /// no usable interface at all. Surfaced for UI ("offline" vs "connecting").
    @Published private(set) var isNetworkReachable: Bool = true
    /// True while the user belongs to at least one multi-member encrypted group
    /// or has verified direct Nostr routes so default Nostr relays stay active
    /// even without 1:1 mutual favorites or location permission.
    @Published private(set) var hasNostrGroups: Bool = false
    private var hasGroupsOrRoutes = false
    private var holdsForFavoriteNotification = false

    private var cancellables = Set<AnyCancellable>()
    private var started = false
    /// Storage key for the Tor preference. Exposed as a `nonisolated` constant
    /// so off-main callers can read the preference without hopping to the main
    /// actor; see `persistedTorPreference(in:)`.
    nonisolated static let torPreferenceKey = "networkActivationService.userTorEnabled"
    private var torAutoStartDesired: Bool = false
    private var temporaryTorHolds: Set<UUID> = []
    private let storage: UserDefaults
    private let locationPermissionPublisher: AnyPublisher<LocationChannelManager.PermissionState, Never>
    private let mutualFavoritesPublisher: AnyPublisher<Set<Data>, Never>
    private let selectedChannelPublisher: AnyPublisher<ChannelID, Never>
    private let hasNostrGroupsPublisher: AnyPublisher<Bool, Never>
    private let hasFeedActivityPublisher: AnyPublisher<Void, Never>
    private let permissionProvider: () -> LocationChannelManager.PermissionState
    private let mutualFavoritesProvider: () -> Set<Data>
    private let locationChannelSelectedProvider: () -> Bool
    private let externalHasNostrGroupsProvider: () -> Bool
    private let hasFeedActivityProvider: () -> Bool
    private let reachabilityMonitor: NetworkReachabilityMonitoring
    private let torController: NetworkActivationTorControlling
    // Resolved lazily: NostrRelayManager.init() reads NetworkActivationService.shared
    // (via its live dependencies), so capturing NostrRelayManager.shared here would
    // re-enter whichever singleton's dispatch_once started first and trap at launch.
    private lazy var relayController: NetworkActivationRelayControlling = relayControllerProvider()
    private let relayControllerProvider: () -> NetworkActivationRelayControlling
    private let proxyController: NetworkActivationProxyControlling
    private let notificationCenter: NotificationCenter

    private init() {
        storage = .standard
        locationPermissionPublisher = LocationChannelManager.shared.$permissionState.eraseToAnyPublisher()
        mutualFavoritesPublisher = FavoritesPersistenceService.shared.$mutualFavorites.eraseToAnyPublisher()
        selectedChannelPublisher = LocationChannelManager.shared.$selectedChannel.eraseToAnyPublisher()
        hasNostrGroupsPublisher = Empty().eraseToAnyPublisher()
        hasFeedActivityPublisher = Publishers.Merge(
            NotificationCenter.default.publisher(for: NostrFollowsStore.didChangeNotification)
                .receive(on: DispatchQueue.main)
                .compactMap { note -> Void? in
                    MainActor.assumeIsolated {
                        (note.object as AnyObject? === NostrFollowsStore.shared) ? () : nil
                    }
                },
            NotificationCenter.default.publisher(for: NostrProfileStore.didChangeNotification)
                .receive(on: DispatchQueue.main)
                .compactMap { note -> Void? in
                    MainActor.assumeIsolated {
                        (note.object as AnyObject? === NostrProfileStore.shared) ? () : nil
                    }
                }
        ).eraseToAnyPublisher()
        permissionProvider = { LocationChannelManager.shared.permissionState }
        mutualFavoritesProvider = { FavoritesPersistenceService.shared.mutualFavorites }
        locationChannelSelectedProvider = {
            if case .location = LocationChannelManager.shared.selectedChannel { return true }
            return false
        }
        externalHasNostrGroupsProvider = { false }
        hasFeedActivityProvider = {
            !NostrFollowsStore.shared.explicitFollows.isEmpty
                || NostrProfileStore.shared.isPublicHandleEnabled
        }
        reachabilityMonitor = NWPathReachabilityMonitor()
        torController = TorManager.shared
        relayControllerProvider = { NostrRelayManager.shared }
        proxyController = TorURLSession.shared
        notificationCenter = .default
    }

    internal init(
        storage: UserDefaults,
        locationPermissionPublisher: AnyPublisher<LocationChannelManager.PermissionState, Never>,
        mutualFavoritesPublisher: AnyPublisher<Set<Data>, Never>,
        permissionProvider: @escaping () -> LocationChannelManager.PermissionState,
        mutualFavoritesProvider: @escaping () -> Set<Data>,
        selectedChannelPublisher: AnyPublisher<ChannelID, Never> = Empty().eraseToAnyPublisher(),
        locationChannelSelectedProvider: @escaping () -> Bool = { false },
        hasNostrGroupsPublisher: AnyPublisher<Bool, Never> = Empty().eraseToAnyPublisher(),
        hasNostrGroupsProvider: @escaping () -> Bool = { false },
        hasFeedActivityPublisher: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher(),
        hasFeedActivityProvider: @escaping () -> Bool = { false },
        reachabilityMonitor: NetworkReachabilityMonitoring,
        torController: NetworkActivationTorControlling,
        relayController: NetworkActivationRelayControlling,
        proxyController: NetworkActivationProxyControlling,
        notificationCenter: NotificationCenter = .default
    ) {
        self.storage = storage
        self.locationPermissionPublisher = locationPermissionPublisher
        self.mutualFavoritesPublisher = mutualFavoritesPublisher
        self.permissionProvider = permissionProvider
        self.mutualFavoritesProvider = mutualFavoritesProvider
        self.selectedChannelPublisher = selectedChannelPublisher
        self.locationChannelSelectedProvider = locationChannelSelectedProvider
        self.hasNostrGroupsPublisher = hasNostrGroupsPublisher
        self.externalHasNostrGroupsProvider = hasNostrGroupsProvider
        self.hasGroupsOrRoutes = hasNostrGroupsProvider()
        self.hasNostrGroups = hasGroupsOrRoutes
        self.hasFeedActivityPublisher = hasFeedActivityPublisher
        self.hasFeedActivityProvider = hasFeedActivityProvider
        self.reachabilityMonitor = reachabilityMonitor
        self.torController = torController
        self.relayControllerProvider = { relayController }
        self.proxyController = proxyController
        self.notificationCenter = notificationCenter
    }

    #if DEBUG
    /// Isolated offline instance for `--ui-testing` launches so Settings and
    /// privacy-mode transitions persist Tor preference only in the ephemeral
    /// UI-test `UserDefaults` suite without touching `.standard` or live networking.
    static func makeForUITesting(storage: UserDefaults) -> NetworkActivationService {
        NetworkActivationService(
            storage: storage,
            locationPermissionPublisher: Empty().eraseToAnyPublisher(),
            mutualFavoritesPublisher: Empty().eraseToAnyPublisher(),
            permissionProvider: { .denied },
            mutualFavoritesProvider: { [] },
            reachabilityMonitor: UITestReachabilityMonitor(),
            torController: UITestTorController(),
            relayController: UITestRelayController(),
            proxyController: UITestProxyController(),
            notificationCenter: NotificationCenter()
        )
    }

    private final class UITestReachabilityMonitor: NetworkReachabilityMonitoring {
        var isReachable: Bool { false }
        var reachabilityPublisher: AnyPublisher<Bool, Never> { Empty().eraseToAnyPublisher() }
        var pathDidChangePublisher: AnyPublisher<Void, Never> { Empty().eraseToAnyPublisher() }
        var pathChangeEventPublisher: AnyPublisher<NetworkPathChangeEvent, Never> { Empty().eraseToAnyPublisher() }
        func start() {}
        func stop() {}
    }

    private final class UITestTorController: NetworkActivationTorControlling {
        func setAutoStartAllowed(_: Bool) {}
        func startIfNeeded() {}
        func shutdownCompletely() {}
    }

    private final class UITestRelayController: NetworkActivationRelayControlling {
        func connect() {}
        func disconnect() {}
        func resetForPanicWipe() {}
        func resetForNetworkRecovery() {}
        func recoverFailedRelays() {}
    }

    private final class UITestProxyController: NetworkActivationProxyControlling {
        func setProxyMode(useTor _: Bool) {}
        func rebuild() {}
    }
    #endif

    /// Whether Tor routing is switched on, read without main-actor isolation.
    ///
    /// This is the *preference*, not live Tor readiness. Background work that
    /// must decide whether waiting for Tor is even meaningful needs the
    /// preference: when someone has deliberately turned Tor off, requests are
    /// intended to go direct, so waiting on a client that has been shut down
    /// would only burn the bootstrap timeout. When the preference is on, callers
    /// must still wait for readiness rather than falling back to clearnet.
    nonisolated static func persistedTorPreference(
        in defaults: UserDefaults = TestEnvironment.appUserDefaults
    ) -> Bool {
        // Stealth Mode always enforces Tor routing fail-closed.
        if PrivacyModeSettings.currentMode(in: defaults) == .stealth {
            return true
        }
        if let stored = defaults.object(forKey: torPreferenceKey) as? Bool {
            return stored
        }
        // Tor defaults ON everywhere so Nostr relays cannot correlate IPs to
        // rough locations; disabling Tor requires an explicit opt-out.
        return true
    }

    func start() {
        guard self !== Self.shared || !TestEnvironment.isRunningTests else { return }
        guard !started else { return }
        started = true
        temporaryTorHolds.removeAll()

        userTorEnabled = Self.persistedTorPreference(in: storage)

        // Begin (idempotent) reachability monitoring and seed initial state.
        reachabilityMonitor.start()
        isNetworkReachable = reachabilityMonitor.isReachable

        // Initial compute
        let allowed = effectiveAllowed()
        activationAllowed = allowed
        torAutoStartDesired = allowed && userTorEnabled
        proxyController.setProxyMode(useTor: userTorEnabled)
        torController.setAutoStartAllowed(torAutoStartDesired)
        applyTorLifecycle(torDesired: torAutoStartDesired)
        if allowed {
            relayController.connect()
        } else {
            relayController.disconnect()
        }

        // React to location permission changes
        locationPermissionPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.reevaluate()
            }
            .store(in: &cancellables)

        // React to mutual favorites changes
        mutualFavoritesPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.reevaluate()
            }
            .store(in: &cancellables)

        // React to entering or leaving a location channel, which can flip the
        // gate on its own for someone with no location permission and no
        // mutual favorites.
        selectedChannelPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.reevaluate()
            }
            .store(in: &cancellables)

        // React to multi-member hybrid group / contact Nostr route changes.
        hasNostrGroupsPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hasGroups in
                self?.setHasNostrGroups(hasGroups)
            }
            .store(in: &cancellables)

        // React to explicit Nostr follows or opt-in Public Handle changes so
        // Home Feed can connect without requiring location permission or DMs.
        hasFeedActivityPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.reevaluate()
            }
            .store(in: &cancellables)

        // React to network reachability changes (debounced, unsatisfied-only).
        reachabilityMonitor.reachabilityPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] reachable in
                guard let self else { return }
                guard reachable != self.isNetworkReachable else { return }
                self.isNetworkReachable = reachable
                SecureLogger.info(
                    "NetworkActivationService: isNetworkReachable -> \(reachable)",
                    category: .session
                )
                self.reevaluate()
            }
            .store(in: &cancellables)

        // React to interface transitions or brief (<debounce) offline blips
        // while staying reachable: clear transient DNS/backoff failures so
        // relays recover immediately, and notify Tor so an interface switch
        // (Wi-Fi ↔ Cellular) rebuilds blackholed guard connections.
        reachabilityMonitor.pathChangeEventPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] event in
                guard let self, self.started, self.activationAllowed else { return }
                if self.userTorEnabled && self.torAutoStartDesired {
                    self.torController.handleNetworkPathChange(interfaceChanged: event == .interfaceChanged)
                }
                self.relayController.recoverFailedRelays()
            }
            .store(in: &cancellables)
    }

    func setHasNostrGroups(_ hasGroups: Bool) {
        hasGroupsOrRoutes = hasGroups
        updateHasNostrGroups()
    }

    /// Keeps the network up while a favorite notification waits for a relay.
    /// It only holds a gate that policy already opens: a notification must not
    /// start Tor or relays for someone who uses no internet feature.
    func setHasPendingFavoriteNotification(_ pending: Bool) {
        holdsForFavoriteNotification = pending && basePolicyAllowed()
        updateHasNostrGroups()
    }

    /// `NostrRelayManager` drops the default relays when `hasNostrGroups` and
    /// its other inputs are false, so the hold must show in this value.
    private func updateHasNostrGroups() {
        let value = hasGroupsOrRoutes || holdsForFavoriteNotification
        guard value != hasNostrGroups else { return }
        hasNostrGroups = value
        reevaluate()
    }

    /// Stops all internet-facing work at the synchronous panic boundary and
    /// restores the default Tor-enabled posture so a wiped device never stays
    /// on clearnet after recovery. `start()` may be called again only after
    /// the full wipe commits.
    func stopForPanic() {
        cancellables.removeAll()
        started = false
        temporaryTorHolds.removeAll()
        reachabilityMonitor.stop()
        activationAllowed = false
        hasGroupsOrRoutes = false
        holdsForFavoriteNotification = false
        hasNostrGroups = false
        torAutoStartDesired = false
        userTorEnabled = true
        storage.removeObject(forKey: Self.torPreferenceKey)
        relayController.resetForPanicWipe()
        torController.setAutoStartAllowed(false)
        proxyController.setProxyMode(useTor: true)
        proxyController.rebuild()
        applyTorLifecycle(torDesired: false)
    }

    /// Temporarily permits Tor-only bootstrap while a post-panic `/v1/unregister`
    /// revocation runs on a device whose normal network activation gate stays
    /// closed (for example, no Location permission after favorites and groups
    /// were wiped). Relays stay disconnected and clearnet is never enabled.
    func beginTemporaryTorForPanicRevocation() -> UUID? {
        guard started, userTorEnabled, reachabilityMonitor.isReachable else {
            return nil
        }
        let holdID = UUID()
        temporaryTorHolds.insert(holdID)
        reevaluate()
        return holdID
    }

    func endTemporaryTorForPanicRevocation(_ holdID: UUID) {
        guard temporaryTorHolds.remove(holdID) != nil else { return }
        guard started else { return }
        reevaluate()
    }

    func setUserTorEnabled(_ enabled: Bool) {
        // Stealth Mode enforces Tor fail-closed; turning Tor off requires Everyday Mode.
        let effectiveEnabled = PrivacyModeSettings.currentMode(in: storage) == .stealth ? true : enabled
        let changed = effectiveEnabled != userTorEnabled
        let hasStoredPreference = storage.object(forKey: Self.torPreferenceKey) != nil
        guard changed || !hasStoredPreference else { return }
        userTorEnabled = effectiveEnabled
        storage.set(effectiveEnabled, forKey: Self.torPreferenceKey)
        guard changed else { return }
        notificationCenter.post(
            name: .TorUserPreferenceChanged,
            object: nil,
            userInfo: ["enabled": effectiveEnabled]
        )
        if started {
            reevaluate(proxyPreferenceChanged: true)
        } else {
            proxyController.setProxyMode(useTor: effectiveEnabled)
        }
    }

    private func reevaluate(proxyPreferenceChanged: Bool = false) {
        guard started else { return }
        let allowed = effectiveAllowed()
        let torDesired = (allowed || !temporaryTorHolds.isEmpty) && userTorEnabled && reachabilityMonitor.isReachable
        let statusChanged = allowed != activationAllowed
        let torChanged = torDesired != torAutoStartDesired
        if statusChanged {
            SecureLogger.info("NetworkActivationService: activationAllowed -> \(allowed)", category: .session)
            activationAllowed = allowed
        }

        // Disconnect relay sockets BEFORE switching transport path or shutting
        // down Tor so no socket can race across the proxy transition.
        if (allowed && (torChanged || proxyPreferenceChanged)) || (!allowed && statusChanged) {
            relayController.disconnect()
        }

        if proxyPreferenceChanged {
            proxyController.setProxyMode(useTor: userTorEnabled)
        }

        if statusChanged || torChanged {
            torAutoStartDesired = torDesired
            torController.setAutoStartAllowed(torDesired)
            applyTorLifecycle(torDesired: torDesired)
        }

        if allowed {
            if statusChanged || proxyPreferenceChanged {
                // Clear stale transport-specific bans (e.g. a relay that failed
                // under direct vs Tor) immediately on gate reopen or proxy toggle.
                relayController.resetForNetworkRecovery()
            } else {
                relayController.connect()
            }
        }
    }

    /// Base policy: who is allowed to use the network at all (permission or a
    /// mutual favorite), ignoring current link state.
    private func basePolicyAllowed() -> Bool {
        let permOK = permissionProvider() == .authorized
        let hasMutual = !mutualFavoritesProvider().isEmpty
        // Being in a location channel counts too. Teleporting into a geohash
        // needs no location permission, so someone who denied location and has
        // no mutual favorites could sit in a channel that never connects: the
        // gate suppressed Tor and the relays, and nothing said why. The channel
        // is itself an internet feature in active use, which is exactly what
        // this gate is meant to detect.
        let inLocationChannel = locationChannelSelectedProvider()
        let inHybridGroup = hasNostrGroups || externalHasNostrGroupsProvider()
        let hasFeedActivity = hasFeedActivityProvider()
        return permOK || hasMutual || inLocationChannel || inHybridGroup || hasFeedActivity
    }

    /// Effective gate: base policy AND a usable network path. When there is
    /// provably no network, Tor bootstrap and relay reconnects are suppressed.
    private func effectiveAllowed() -> Bool {
        basePolicyAllowed() && reachabilityMonitor.isReachable
    }

    private func applyTorLifecycle(torDesired: Bool) {
        if torDesired {
            torController.startIfNeeded()
        } else {
            torController.shutdownCompletely()
        }
    }
}
