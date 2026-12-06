import Combine
import Foundation
import Observation

@Observable
@MainActor
final class LocationChannelsModel {
    private(set) var permissionState: LocationChannelManager.PermissionState
    private(set) var availableChannels: [GeohashChannel]
    private(set) var selectedChannel: ChannelID
    private(set) var teleported: Bool
    private(set) var bookmarks: [String]
    private(set) var bookmarkNames: [String: String]
    private(set) var locationNames: [GeohashChannelLevel: String]
    private(set) var userTorEnabled: Bool
    private(set) var gatewayEnabled: Bool

    @ObservationIgnored private let manager: LocationChannelManager
    @ObservationIgnored private let network: NetworkActivationService
    @ObservationIgnored private let gateway: GatewayService
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()

    var selectedChannelPublisher: AnyPublisher<ChannelID, Never> {
        manager.$selectedChannel.eraseToAnyPublisher()
    }

    var teleportedPublisher: AnyPublisher<Bool, Never> {
        manager.$teleported.eraseToAnyPublisher()
    }

    var availableChannelsPublisher: AnyPublisher<[GeohashChannel], Never> {
        manager.$availableChannels.eraseToAnyPublisher()
    }

    init(
        manager: LocationChannelManager? = nil,
        network: NetworkActivationService? = nil,
        gateway: GatewayService? = nil
    ) {
        let manager = manager ?? .shared
        let network = network ?? .shared
        let gateway = gateway ?? .shared

        self.manager = manager
        self.network = network
        self.gateway = gateway
        self.gatewayEnabled = gateway.isEnabled
        self.permissionState = manager.permissionState
        self.availableChannels = manager.availableChannels
        self.selectedChannel = manager.selectedChannel
        self.teleported = manager.teleported
        self.bookmarks = manager.bookmarks
        self.bookmarkNames = manager.bookmarkNames
        self.locationNames = manager.locationNames
        self.userTorEnabled = network.userTorEnabled

        bind()
    }

    var currentBuildingGeohash: String? {
        availableChannels.first(where: { $0.level == .building })?.geohash
    }

    func isBookmarked(_ geohash: String) -> Bool {
        // The manager is not tracked; reading the mirror refreshes the view.
        _ = bookmarks
        return manager.isBookmarked(geohash)
    }

    func enableLocationChannels() {
        manager.enableLocationChannels()
    }

    func refreshChannels() {
        manager.refreshChannels()
    }

    func enableAndRefresh() {
        // `enableLocationChannels()` already requests a one-shot location when
        // authorized; only call `refreshChannels()` if not already triggered.
        manager.enableLocationChannels()
    }

    func beginLiveRefresh(owner: String = "default") {
        manager.beginLiveRefresh(owner: owner)
    }

    func endLiveRefresh(owner: String = "default") {
        manager.endLiveRefresh(owner: owner)
    }

    func select(_ channel: ChannelID) {
        manager.select(channel)
    }

    func markTeleported(for geohash: String, _ flag: Bool) {
        manager.markTeleported(for: geohash, flag)
    }

    func toggleBookmark(_ geohash: String) {
        manager.toggleBookmark(geohash)
    }

    func resolveBookmarkNameIfNeeded(for geohash: String) {
        manager.resolveBookmarkNameIfNeeded(for: geohash)
    }

    func locationName(for level: GeohashChannelLevel) -> String? {
        locationNames[level]
    }

    /// Resolves the header title for a place room without letting the user's
    /// own GPS location names bleed into teleported or popular regions.
    nonisolated static func resolveDisplayTitle(
        for channel: GeohashChannel,
        availableChannels: [GeohashChannel],
        locationNames: [GeohashChannelLevel: String],
        bookmarkNames: [String: String],
        explicitTitle: String? = nil
    ) -> String {
        if let explicit = explicitTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return explicit
        }
        if availableChannels.contains(where: { $0.geohash == channel.geohash }),
           let localName = locationNames[channel.level]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !localName.isEmpty {
            return localName
        }
        if let bookmarkName = bookmarkNames[channel.geohash]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !bookmarkName.isEmpty {
            return bookmarkName
        }
        return "#\(channel.geohash)"
    }

    func displayTitle(for channel: GeohashChannel, explicitTitle: String? = nil) -> String {
        Self.resolveDisplayTitle(
            for: channel,
            availableChannels: availableChannels,
            locationNames: locationNames,
            bookmarkNames: bookmarkNames,
            explicitTitle: explicitTitle
        )
    }

    func setUserTorEnabled(_ enabled: Bool) {
        network.setUserTorEnabled(enabled)
    }

    func refreshMeshChannelsIfNeeded() {
        guard case .mesh = selectedChannel,
              permissionState == .authorized,
              availableChannels.isEmpty else {
            return
        }
        refreshChannels()
    }

    /// Selects a place channel (from bookmarks, Home Feed, or deep links) while
    /// keeping saved teleport state intact when no current regional fix is
    /// loaded (for example after location permission is revoked).
    func selectPlaceChannel(_ channel: GeohashChannel) {
        let trimmed = channel.geohash.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Geohash.isValidGeohash(trimmed) else {
            return
        }
        let normalized = trimmed.lowercased()
        let canonical = GeohashChannel(
            level: GeohashCoverage.level(forLength: normalized.count),
            geohash: normalized
        )
        if !availableChannels.isEmpty {
            let isRegional = availableChannels.contains { $0.geohash == normalized }
            markTeleported(for: normalized, !isRegional)
        }
        select(.location(canonical))
    }

    @discardableResult
    func openLocationChannel(for geohash: String) -> GeohashChannel? {
        let trimmed = geohash.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Geohash.isValidGeohash(trimmed) else {
            return nil
        }
        let normalized = trimmed.lowercased()

        let channel = GeohashChannel(level: GeohashCoverage.level(forLength: normalized.count), geohash: normalized)
        selectPlaceChannel(channel)
        return channel
    }

    @discardableResult
    func teleport(to geohash: String) -> GeohashChannel? {
        let trimmed = geohash.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Geohash.isValidGeohash(trimmed) else {
            return nil
        }
        let normalized = trimmed.lowercased()
        let channel = GeohashChannel(level: GeohashCoverage.level(forLength: normalized.count), geohash: normalized)
        markTeleported(for: normalized, true)
        select(.location(channel))
        return channel
    }

    private func bind() {
        mirror(manager.$permissionState, to: \.permissionState)
        mirror(manager.$availableChannels, to: \.availableChannels)
        mirror(manager.$selectedChannel, to: \.selectedChannel)
        mirror(manager.$teleported, to: \.teleported)
        mirror(manager.$bookmarks, to: \.bookmarks)
        mirror(manager.$bookmarkNames, to: \.bookmarkNames)
        mirror(manager.$locationNames, to: \.locationNames)
        mirror(network.$userTorEnabled, to: \.userTorEnabled)
        mirror(gateway.$isEnabled, to: \.gatewayEnabled)
    }

    private func mirror<Value: Equatable>(
        _ publisher: Published<Value>.Publisher,
        to keyPath: ReferenceWritableKeyPath<LocationChannelsModel, Value>
    ) {
        publisher
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                guard let self, self[keyPath: keyPath] != value else { return }
                self[keyPath: keyPath] = value
            }
            .store(in: &cancellables)
    }
}
