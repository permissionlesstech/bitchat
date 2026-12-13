@testable import bitchat

/// Routes public geochat sends to a local handoff without a live relay
/// directory, internet activation or nearby Bluetooth peers.
@MainActor
final class RecordingGeohashGateway {
    private(set) var uplinks: [(event: NostrEvent, geohash: String)] = []

    init(for viewModel: ChatViewModel) {
        var dependencies = GeohashSubscriptionDependencies.live
        dependencies.closestRelays = { _, _ in [] }
        dependencies.uplinkViaMesh = { [self] event, geohash in
            uplinks.append((event, geohash))
            return true
        }
        viewModel.nostrCoordinator = ChatNostrCoordinator(context: viewModel, subscriptionDependencies: dependencies)
    }
}
