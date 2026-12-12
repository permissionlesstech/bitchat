//
// GeoChannelCoordinator.swift
// bitchat
//
// Centralizes Combine wiring for location channel selection and sampling.
//

import Combine
import Foundation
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

    private weak var context: (any GeoChannelContext)?

    private var cancellables = Set<AnyCancellable>()
    private var permissionState: LocationChannelManager.PermissionState

    init(
        locationManager: LocationChannelManager? = nil,
        bookmarksStore: GeohashBookmarksStore? = nil,
        torManager: TorManager? = nil,
        context: any GeoChannelContext
    ) {
        let resolvedLocationManager = locationManager ?? Self.defaultLocationManager()
        self.locationManager = resolvedLocationManager
        self.bookmarksStore = bookmarksStore ?? GeohashBookmarksStore.shared
        self.torManager = torManager ?? Self.defaultTorManager()
        self.permissionState = resolvedLocationManager.permissionState
        self.context = context

        start()
    }

    func start() {
        locationManager.$selectedChannel
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] channel in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.context?.switchLocationChannel(to: channel)
                    self.updateSampling()
                }
            }
            .store(in: &cancellables)

        // These sinks run one main-queue turn after the change, and a panic
        // wipe clears both lists in one go. `updateSampling` reads both lists
        // live, so whichever sink runs first already sees the wipe and never
        // opens the old cells again.
        locationManager.$availableChannels
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateSampling()
            }
            .store(in: &cancellables)

        bookmarksStore.$bookmarks
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateSampling()
            }
            .store(in: &cancellables)

        locationManager.$permissionState
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                self.permissionState = state
                if state == .authorized {
                    self.locationManager.refreshChannels()
                }
                // Revocation also clears the cached channels, but recompute
                // regardless of direction so tearing down regional sampling
                // never depends on that list being current.
                self.updateSampling()
            }
            .store(in: &cancellables)

        permissionState = locationManager.permissionState
        if permissionState == .authorized {
            locationManager.refreshChannels()
        }
        updateSampling()
    }

    /// Regional geohashes eligible for background sampling.
    /// Automatic passive disclosure stops at precision ≤ 5 (region/province/city)
    /// so neighborhood (6), block (7, ~153m), and building (8) cells are never
    /// subscribed passively while the user stays on Mesh.
    /// `docs/GeohashPresenceSpec.md` sets this limit for presence broadcasts;
    /// this app uses the same limit for passive sampling. Bookmarks are
    /// explicit user choices and remain eligible.
    private var sampledRegionalGeohashes: [String] {
        guard permissionState == .authorized else { return [] }
        return locationManager.availableChannels
            .filter { $0.level.precision <= GeohashChannelLevel.city.precision }
            .map { $0.geohash }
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
