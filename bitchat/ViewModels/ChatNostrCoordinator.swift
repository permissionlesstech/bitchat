import BitFoundation
import Foundation

/// The surface `ChatNostrCoordinator` needs from its owner.
///
/// Inherits the component contexts (`GeohashSubscriptionContext`,
/// `NostrInboundPipelineContext`, `GeoPresenceContext`) so a single object —
/// `ChatViewModel` in production, one mock in tests — can back the whole
/// Nostr stack. The members declared here are only the residual geohash
/// lookup and DM helpers the slimmed coordinator still owns.
@MainActor
protocol ChatNostrContext: GeohashSubscriptionContext, NostrInboundPipelineContext, GeoPresenceContext {
    var nostrKeyMapping: [PeerID: String] { get }
    func startPrivateChat(with peerID: PeerID)
    func visibleGeohashPeople() -> [GeoPerson]
}

extension ChatViewModel: ChatNostrContext {
    // All requirements — including the component-context witnesses declared
    // in `GeohashSubscriptionManager.swift`, `NostrInboundPipeline.swift`,
    // `GeoPresenceTracker.swift`, and the favorites/notification witnesses in
    // `ChatPrivateConversationCoordinator.swift`,
    // `ChatPeerIdentityCoordinator.swift`, and
    // `ChatVerificationCoordinator.swift` — already exist on `ChatViewModel`.
}

/// Thin facade over the Nostr stack: owns and wires the three components and
/// keeps the residual geohash lookup and DM helpers that fit none of them.
///
/// - `subscriptions`: relay lifecycle and subscription IDs
///   (`GeohashSubscriptionManager`)
/// - `inbound`: the hot event -> message/payload pipeline
///   (`NostrInboundPipeline`)
/// - `presence`: teleport marking, sampling dedup, notification cooldown
///   (`GeoPresenceTracker`)
final class ChatNostrCoordinator {
    private weak var context: (any ChatNostrContext)?
    let presence: GeoPresenceTracker
    let inbound: NostrInboundPipeline
    let subscriptions: GeohashSubscriptionManager

    init(
        context: any ChatNostrContext,
        peerInteropStore: NostrPeerInteropStore = NostrPeerInteropStore()
    ) {
        self.context = context
        let presence = GeoPresenceTracker(context: context)
        let inbound = NostrInboundPipeline(
            context: context,
            presence: presence,
            peerInteropStore: peerInteropStore
        )
        self.presence = presence
        self.inbound = inbound
        self.subscriptions = GeohashSubscriptionManager(context: context, inbound: inbound, presence: presence)
    }

    @MainActor
    func nostrPubkeyForDisplayName(_ name: String) -> String? {
        guard let context else { return nil }
        for person in context.visibleGeohashPeople() where person.displayName == name {
            return person.id
        }
        for (pub, nick) in context.geoNicknames where nick == name {
            return pub
        }
        return nil
    }

    @MainActor
    func startGeohashDM(withPubkeyHex hex: String, inGeohash explicitGeohash: String? = nil) {
        guard let context, let geohash = explicitGeohash ?? context.currentGeohash else { return }
        let convKey = PeerID(nostr_: hex, geohash: geohash)
        context.registerNostrKeyMapping(hex, for: convKey)
        context.registerGeoDMGeohash(geohash, for: convKey)
        context.startPrivateChat(with: convKey)
    }

    @MainActor
    func fullNostrHex(forSenderPeerID senderID: PeerID) -> String? {
        guard let context else { return nil }
        return context.nostrKeyMapping[senderID]
    }

    @MainActor
    func geohashDisplayName(for convKey: PeerID) -> String {
        guard let context else { return convKey.bare }
        // A location-channel sender ID holds the sender's own key, so it has
        // a name even when no key is recorded for it.
        guard let full = context.nostrKeyMapping[convKey] ?? (convKey.isGeoChat ? convKey.bare : nil) else {
            return convKey.bare
        }
        return context.displayNameForNostrPubkey(full)
    }
}
