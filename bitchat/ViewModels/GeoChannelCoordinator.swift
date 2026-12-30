//
// GeoChannelCoordinator.swift
// bitchat
//
// Centralizes observation wiring for location channel selection and sampling.
//

import Combine
import Foundation
import Observation
import Tor

/// The narrow surface `GeoChannelCoordinator` needs from its owner.
///
/// Follows the `ChatDeliveryContext` exemplar: the coordinator depends on the
/// minimal context it actually uses instead of capturing `ChatViewModel` in
/// per-callback closures. This keeps the coordinator independently testable
/// (see `GeoChannelCoordinatorContextTests`) and makes its true dependencies
/// explicit. Held `weak` — the owner retains the coordinator, and every
/// callback was previously a `[weak viewModel]` capture.
@MainActor
protocol GeoChannelContext: AnyObject {
    func switchLocationChannel(to channel: ChannelID)
    func beginGeohashSampling(for geohashes: [String])
    func endGeohashSampling()
}

// `switchLocationChannel(to:)`, `beginGeohashSampling(for:)`, and
// `endGeohashSampling()` are satisfied by existing `ChatViewModel` members.
extension ChatViewModel: GeoChannelContext {}

@MainActor
final class GeoChannelCoordinator {
    private let locationManager: LocationChannelManager
    private let bookmarksStore: GeohashBookmarksStore
    private let torManager: TorManager
    private let notificationCenter: NotificationCenter

    private weak var context: (any GeoChannelContext)?

    private var observations = Set<ObservationToken>()
    private var privacyModeObserver: AnyCancellable?
    private var permissionState: LocationChannelManager.PermissionState

    init(
        locationManager: LocationChannelManager? = nil,
        bookmarksStore: GeohashBookmarksStore? = nil,
        torManager: TorManager? = nil,
        notificationCenter: NotificationCenter = .default,
        context: any GeoChannelContext
    ) {
        let resolvedLocationManager = locationManager ?? Self.defaultLocationManager()
        self.locationManager = resolvedLocationManager
        self.bookmarksStore = bookmarksStore ?? GeohashBookmarksStore.shared
        self.torManager = torManager ?? Self.defaultTorManager()
        self.notificationCenter = notificationCenter
        self.permissionState = resolvedLocationManager.permissionState
        self.context = context

        start()
    }

    func start() {
        observations.removeAll()
        privacyModeObserver = Self.subscribePrivacyModeChanges(
            center: notificationCenter,
            coordinator: self
        )

        ObservationToken.observe({ [weak self] in
            self?.locationManager.selectedChannel
        }) { [weak self] channel in
            guard let self, let channel else { return }
            self.context?.switchLocationChannel(to: channel)
            self.updateSampling()
        }
        .store(in: &observations)

        // These callbacks run one main-queue turn after the change, and a panic
        // wipe clears both lists in one go. `updateSampling` reads both lists
        // live, so whichever fires already sees the wipe and never opens the
        // old cells again.
        ObservationToken.observe { [weak self] in
            guard let self else { return }
            _ = self.locationManager.availableChannels
            _ = self.bookmarksStore.bookmarks
        } onChange: { [weak self] in
            self?.updateSampling()
        }
        .store(in: &observations)

        ObservationToken.observe({ [weak self] in
            self?.locationManager.permissionState
        }) { [weak self] state in
            guard let self, let state else { return }
            self.permissionState = state
            if state == .authorized {
                self.locationManager.refreshChannels()
            }
            // Revocation also clears the cached channels, but recompute
            // regardless of direction so tearing down regional sampling
            // never depends on that list being current.
            self.updateSampling()
        }
        .store(in: &observations)

        let initialChannel = locationManager.selectedChannel
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self,
                      self.locationManager.selectedChannel == initialChannel else { return }
                self.context?.switchLocationChannel(to: initialChannel)
                self.updateSampling()
            }
        }

        permissionState = locationManager.permissionState
        if permissionState == .authorized {
            locationManager.refreshChannels()
        }
        updateSampling()
    }

    /// Regional geohashes eligible for automatic foreground sampling.
    /// Automatic passive disclosure stops at precision ≤ 5 (region/province/city),
    /// matching the broadcast cap in `docs/GeohashPresenceSpec.md`, so neighborhood (6),
    /// block (7, ~153m), and building (8) cells are never subscribed passively while
    /// the user stays on Mesh. Automatic regional subscriptions stop completely in
    /// Stealth Mode per `docs/privacy-assessment.md`. Bookmarks are explicit user
    /// choices and remain eligible.
    private var sampledRegionalGeohashes: [String] {
        guard permissionState == .authorized, !locationManager.isStealthMode else { return [] }
        return locationManager.availableChannels
            .filter { $0.level.precision <= GeohashChannelLevel.city.precision }
            .map { $0.geohash }
    }

    private nonisolated static func subscribePrivacyModeChanges(
        center: NotificationCenter,
        coordinator: GeoChannelCoordinator
    ) -> AnyCancellable {
        center
            .publisher(for: PrivacyModeSettings.didChangeNotification)
            .sink { [weak coordinator] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        coordinator?.updateSampling()
                    }
                } else {
                    Task { @MainActor [weak coordinator] in
                        coordinator?.updateSampling()
                    }
                }
            }
    }

    private func updateSampling() {
        let union = Array(Set(sampledRegionalGeohashes).union(bookmarksStore.bookmarks))
        guard !union.isEmpty else {
            context?.endGeohashSampling()
            return
        }
        if torManager.isForeground() {
            context?.beginGeohashSampling(for: union)
        } else {
            context?.endGeohashSampling()
        }
    }

    func refreshSampling() {
        updateSampling()
    }
    private static func defaultLocationManager() -> LocationChannelManager {
        LocationChannelManager.shared
    }

    @MainActor
    private static func defaultTorManager() -> TorManager {
        TorManager.shared
    }
}
