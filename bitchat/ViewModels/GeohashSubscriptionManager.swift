import BitFoundation
import BitLogger
import Combine
import CryptoKit
import Foundation
import Tor

/// The narrow surface `GeohashSubscriptionManager` needs from its owner.
///
/// Split out of `ChatNostrContext`: member names are shared with the sibling
/// component contexts so `ChatViewModel` provides a single witness for each.
@MainActor
protocol GeohashSubscriptionContext: AnyObject {
    // MARK: Channel & subscription state
    var activeChannel: ChannelID { get set }
    var currentGeohash: String? { get set }
    var geoSubscriptionID: String? { get }
    var geoDmSubscriptionID: String? { get }
    func setGeoChatSubscriptionID(_ id: String?)
    func setGeoDmSubscriptionID(_ id: String?)
    /// Geohash sampling subscriptions: subscription ID -> geohash.
    var geoSamplingSubs: [String: String] { get }
    func addGeoSamplingSub(_ subID: String, forGeohash geohash: String)
    func removeGeoSamplingSub(_ subID: String)
    /// Clears all sampling subscriptions and returns the removed subscription IDs
    /// so the caller can unsubscribe them from the relay manager.
    func clearGeoSamplingSubs() -> [String]
    var nostrRelayManager: NostrRelayManager? { get }

    // MARK: Public timeline & pipeline
    var messages: [BitchatMessage] { get }
    /// Commits any batched-but-unflushed public messages to the store so a
    /// channel switch never strands them in the pipeline buffer.
    func flushPublicMessagePipeline()
    func refreshVisibleMessages(from channel: ChannelID?)
    func addPublicSystemMessage(_ content: String)
    func addGeohashSystemMessage(_ content: String, geohash: String)

    // MARK: Nostr identity & dedup
    func deriveNostrIdentity(forGeohash geohash: String) throws -> NostrIdentity
    func invalidateCachedGeohashIdentity()
    func currentNostrIdentity() -> NostrIdentity?
    func recordProcessedEphemeralNostrEvent(_ eventID: String)
    func clearProcessedNostrEvents()
    /// Records the Nostr pubkey behind a (possibly virtual) peer ID.
    func registerNostrKeyMapping(_ pubkey: String, for peerID: PeerID)

    // MARK: Geo participants & presence
    var teleportedGeoCount: Int { get }
    func startGeoParticipantRefreshTimer()
    func stopGeoParticipantRefreshTimer()
    func setActiveParticipantGeohash(_ geohash: String?)
    @discardableResult
    func recordGeoParticipant(pubkeyHex: String, seenAt: Date) -> Bool
    func markGeoTeleported(_ pubkeyHexLowercased: String)
    func clearGeoTeleported(_ pubkeyHexLowercased: String)
    func clearTeleportedGeo()
    func clearGeoNicknames()

    // MARK: Location channels
    var isTeleported: Bool { get }
    /// True unless a current regional fix places the device in `geohash`.
    func isGeohashOutsideRegionalChannels(_ geohash: String) -> Bool
}

extension GeohashSubscriptionContext {
    func addGeohashSystemMessage(_ content: String, geohash: String) {
        addPublicSystemMessage(content)
    }

    func invalidateCachedGeohashIdentity() {}
}

extension ChatViewModel: GeohashSubscriptionContext {
    // `activeChannel`, `currentGeohash`, the subscription-ID accessors, the
    // identity members, and the timeline members already have witnesses on
    // `ChatViewModel`. The members below flatten nested service accesses into
    // intent-named calls.

    func flushPublicMessagePipeline() {
        publicMessagePipeline.flushIfNeeded()
    }

    func clearProcessedNostrEvents() {
        deduplicationService.clearNostrCaches()
    }

    func startGeoParticipantRefreshTimer() {
        participantTracker.startRefreshTimer()
    }

    func stopGeoParticipantRefreshTimer() {
        participantTracker.stopRefreshTimer()
    }

    func setActiveParticipantGeohash(_ geohash: String?) {
        participantTracker.setActiveGeohash(geohash)
    }

    func clearGeoTeleported(_ pubkeyHexLowercased: String) {
        locationPresenceStore.clearTeleported(pubkeyHexLowercased)
    }

    func clearTeleportedGeo() {
        locationPresenceStore.clearTeleportedGeo()
    }

    func clearGeoNicknames() {
        locationPresenceStore.clearGeoNicknames()
    }

    var isTeleported: Bool {
        locationManager.teleported
    }

    func isGeohashOutsideRegionalChannels(_ geohash: String) -> Bool {
        !locationManager.availableChannels.contains { $0.geohash == geohash }
    }
}

struct GeohashSubscriptionDependencies: Sendable {
    var defaultRelayManager: @MainActor @Sendable () -> NostrRelayManager
    var closestRelays: @MainActor @Sendable (String, Int) -> [String]
    var isTorReady: @MainActor @Sendable () -> Bool
    var isForeground: @MainActor @Sendable () -> Bool
    var rebroadcastRelayEvent: @MainActor @Sendable (NostrEvent, String, Bool) -> Void
    var uplinkViaMesh: @MainActor @Sendable (NostrEvent, String) -> Bool

    static let live = GeohashSubscriptionDependencies(
        defaultRelayManager: { NostrRelayManager.shared },
        closestRelays: { geohash, count in
            GeoRelayDirectory.shared.closestRelays(toGeohash: geohash, count: count)
        },
        isTorReady: { TorManager.shared.isReady },
        isForeground: { TorManager.shared.isForeground() },
        rebroadcastRelayEvent: { event, geohash, verified in
            GatewayService.shared.rebroadcastRelayEvent(
                event,
                geohash: geohash,
                signatureAlreadyVerified: verified
            )
        },
        uplinkViaMesh: { event, geohash in
            GatewayService.shared.uplinkViaMesh(event: event, geohash: geohash)
        }
    )
}

/// Owns subscription IDs and relay lifecycle for geohash channels, geohash
/// DMs, the account gift-wrap mailbox, and background geohash sampling. The
/// only component that talks to `NostrRelayManager`; inbound events are
/// forwarded to `NostrInboundPipeline` / `GeoPresenceTracker`.
final class GeohashSubscriptionManager {
    private weak var context: (any GeohashSubscriptionContext)?
    private let inbound: NostrInboundPipeline
    private let presence: GeoPresenceTracker
    private let dependencies: GeohashSubscriptionDependencies
    /// Geohashes already told "sent via mesh gateway" this session, so the
    /// notice appears once per channel instead of once per message.
    private var gatewayNoticeGeohashes = Set<String>()
    /// The geochat subscription whose stored history relays may still be
    /// replaying; cleared when its EOSE callback runs. Best effort: the relay
    /// manager also runs that callback on its fallback timeout (e.g. while
    /// Tor is still bootstrapping), and history arriving after it counts as
    /// live activity. See `NostrInboundPipeline`'s `isHistoryReplay`.
    private var replayingGeoSubscriptionID: String?
    /// Normalized geohashes requested for background sampling (before
    /// excluding `context.currentGeohash`). Retained so active-channel
    /// transitions can drop the newly active geohash and restore the departed
    /// geohash without waiting for an external sampling trigger.
    private var desiredSamplingGeohashes = Set<String>()
    private let dmRelayListPublisher = DMRelayListPublisher()
    private var dmRelayListInputsObserver: AnyCancellable?

    init(
        context: any GeohashSubscriptionContext,
        inbound: NostrInboundPipeline,
        presence: GeoPresenceTracker,
        dependencies: GeohashSubscriptionDependencies = .live
    ) {
        self.context = context
        self.inbound = inbound
        self.presence = presence
        self.dependencies = dependencies
    }

    /// Drops all session geohash/sampling state and in-flight NIP-17 relay-list
    /// publication state on panic wipe so dropped relay completions cannot leave
    /// post-wipe publishing wedged or resurrect pre-wipe sampled geohashes.
    @MainActor
    func resetForPanic() {
        dmRelayListInputsObserver?.cancel()
        dmRelayListInputsObserver = nil
        dmRelayListPublisher.resetForPanic()
        gatewayNoticeGeohashes.removeAll()
        replayingGeoSubscriptionID = nil
        desiredSamplingGeohashes.removeAll()
        presence.clearGeoSamplingEventDedup()
    }

    @MainActor
    private func relayManager(for context: any GeohashSubscriptionContext) -> NostrRelayManager {
        context.nostrRelayManager ?? dependencies.defaultRelayManager()
    }

    @MainActor
    func resubscribeCurrentGeohash() {
        guard let context else { return }
        guard case .location(let rawChannel) = context.activeChannel,
              Geohash.isValidGeohash(rawChannel.geohash) else { return }
        let channel = GeohashChannel(level: rawChannel.level, geohash: rawChannel.geohash.lowercased())
        let relayManager = relayManager(for: context)
        guard let oldSubID = context.geoSubscriptionID else {
            switchLocationChannel(to: .location(channel))
            return
        }

        relayManager.unsubscribe(id: oldSubID)
        if let dmSub = context.geoDmSubscriptionID {
            relayManager.unsubscribe(id: dmSub)
            context.setGeoDmSubscriptionID(nil)
        }

        let freshSubID = Self.makeOpaqueSubscriptionID(prefix: "geo")
        context.setGeoChatSubscriptionID(freshSubID)
        subscribeToActiveGeohash(channel, subscriptionID: freshSubID)
    }

    /// Re-establishes the active geohash chat + DM subscriptions only for
    /// whichever half is currently unregistered on the relay manager, without
    /// tearing down or rotating the already-live half.
    @MainActor
    func ensureCurrentGeohashSubscribed() {
        guard let context,
              case .location(let rawChannel) = context.activeChannel,
              Geohash.isValidGeohash(rawChannel.geohash) else { return }
        let channel = GeohashChannel(level: rawChannel.level, geohash: rawChannel.geohash.lowercased())
        let relayManager = relayManager(for: context)
        let hasChatSub = context.geoSubscriptionID.map { relayManager.hasRegisteredSubscription(id: $0) } ?? false
        let hasDmSub = context.geoDmSubscriptionID.map { relayManager.hasRegisteredSubscription(id: $0) } ?? false
        if hasChatSub && hasDmSub {
            return
        }
        if !hasChatSub && !hasDmSub {
            resubscribeCurrentGeohash()
            return
        }
        if !hasChatSub {
            if let oldSubID = context.geoSubscriptionID {
                relayManager.unsubscribe(id: oldSubID)
            }
            let freshSubID = Self.makeOpaqueSubscriptionID(prefix: "geo")
            context.setGeoChatSubscriptionID(freshSubID)
            subscribeGeoChat(channel, subscriptionID: freshSubID)
        }
        if !hasDmSub {
            if let oldDmSub = context.geoDmSubscriptionID {
                relayManager.unsubscribe(id: oldDmSub)
                context.setGeoDmSubscriptionID(nil)
            }
            subscribeGeoDM(channel)
        }
    }

    private static func makeOpaqueSubscriptionID(prefix: String) -> String {
        "\(prefix)-\(UUID().uuidString.prefix(12).lowercased())"
    }

    private static func eventMatchesGeohash(_ event: NostrEvent, geohash expected: String) -> Bool {
        let normalized = expected.lowercased()
        return event.tags.contains { tag in
            tag.count >= 2 && tag[0].lowercased() == "g" && tag[1].lowercased() == normalized
        }
    }

    @MainActor
    func switchLocationChannel(to requestedChannel: ChannelID) {
        guard let context else { return }
        let channel: ChannelID
        switch requestedChannel {
        case .mesh:
            channel = .mesh
        case .location(let raw):
            if Geohash.isValidGeohash(raw.geohash) {
                channel = .location(GeohashChannel(level: raw.level, geohash: raw.geohash.lowercased()))
            } else {
                channel = .mesh
            }
        }
        context.flushPublicMessagePipeline()
        context.activeChannel = channel

        context.clearProcessedNostrEvents()
        switch channel {
        case .mesh:
            context.refreshVisibleMessages(from: .mesh)
            let emptyMesh = context.messages.filter { $0.content.trimmed.isEmpty }.count
            if emptyMesh > 0 {
                SecureLogger.debug("RenderGuard: mesh timeline contains \(emptyMesh) empty messages", category: .nostr)
            }
            context.stopGeoParticipantRefreshTimer()
            context.setActiveParticipantGeohash(nil)
            context.clearTeleportedGeo()

        case .location:
            context.refreshVisibleMessages(from: channel)
        }

        let relayManager = relayManager(for: context)
        let departedGeohash = context.currentGeohash?.lowercased()
        if let sub = context.geoSubscriptionID {
            relayManager.unsubscribe(id: sub)
            context.setGeoChatSubscriptionID(nil)
        }
        if let dmSub = context.geoDmSubscriptionID {
            relayManager.unsubscribe(id: dmSub)
            context.setGeoDmSubscriptionID(nil)
        }
        context.currentGeohash = nil
        context.setActiveParticipantGeohash(nil)
        context.clearGeoNicknames()

        guard case .location(let channel) = channel else {
            reconcileGeohashSamplingIfNeeded()
            if let departedGeohash,
               !context.geoSamplingSubs.values.contains(where: { $0.lowercased() == departedGeohash }) {
                relayManager.disconnectIsolationContext(.nostrGeo(departedGeohash))
            }
            return
        }
        context.currentGeohash = channel.geohash
        context.setActiveParticipantGeohash(channel.geohash)

        // Drop any duplicate background sampling subscription for the now-active
        // geohash and restore sampling for any previously active desired geohash.
        reconcileGeohashSamplingIfNeeded()
        if let departedGeohash,
           departedGeohash != channel.geohash.lowercased(),
           !context.geoSamplingSubs.values.contains(where: { $0.lowercased() == departedGeohash }) {
            relayManager.disconnectIsolationContext(.nostrGeo(departedGeohash))
        }

        if let identity = try? context.deriveNostrIdentity(forGeohash: channel.geohash) {
            relayManager.recordDerivedGeohashIdentity(pubkeyHex: identity.publicKeyHex, geohash: channel.geohash)
            context.recordGeoParticipant(pubkeyHex: identity.publicKeyHex, seenAt: Date())
            let key = identity.publicKeyHex.lowercased()
            if context.isTeleported && context.isGeohashOutsideRegionalChannels(channel.geohash) {
                context.markGeoTeleported(key)
                SecureLogger.info(
                    "GeoTeleport: channel switch mark self teleported key=\(key.prefix(8))… total=\(context.teleportedGeoCount)",
                    category: .nostr
                )
            } else {
                context.clearGeoTeleported(key)
            }
        }

        // Opaque per-epoch subscription ID prevents both leaking the geohash
        // in wire subscription IDs and stale `onEOSE` races on re-entry.
        let subID = Self.makeOpaqueSubscriptionID(prefix: "geo")
        context.setGeoChatSubscriptionID(subID)
        subscribeToActiveGeohash(channel, subscriptionID: subID)
    }

    @MainActor
    private func subscribeToActiveGeohash(_ channel: GeohashChannel, subscriptionID subID: String) {
        subscribeGeoChat(channel, subscriptionID: subID)
        subscribeGeoDM(channel)
    }

    @MainActor
    private func subscribeGeoChat(_ channel: GeohashChannel, subscriptionID subID: String) {
        guard let context else { return }
        let relayManager = relayManager(for: context)
        let expectedGeohash = channel.geohash.lowercased()
        context.startGeoParticipantRefreshTimer()
        let filter = NostrFilter.geohashEphemeral(
            expectedGeohash,
            since: Date().addingTimeInterval(-TransportConfig.nostrGeohashInitialLookbackSeconds),
            limit: TransportConfig.nostrGeohashInitialLimit
        )
        let subRelays = dependencies.closestRelays(
            expectedGeohash,
            TransportConfig.nostrGeoRelayCount
        )
        let geoIsolationContext = TorURLSession.IsolationContext.nostrGeo(expectedGeohash)
        replayingGeoSubscriptionID = subID
        relayManager.subscribe(
            filter: filter,
            id: subID,
            relayUrls: subRelays,
            isolationContext: geoIsolationContext,
            handler: { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self,
                          let context = self.context,
                          context.geoSubscriptionID == subID,
                          context.currentGeohash?.lowercased() == expectedGeohash,
                          Self.eventMatchesGeohash(event, geohash: expectedGeohash) else {
                        return
                    }
                    self.inbound.handleNostrEvent(event, isHistoryReplay: self.replayingGeoSubscriptionID == subID)
                    // Gateway downlink: rebroadcast verified, channel-matched relay
                    // events onto the mesh (no-op unless gateway mode is on).
                    self.dependencies.rebroadcastRelayEvent(event, expectedGeohash, true)
                }
            },
            onEOSE: { [weak self] in
                MainActor.assumeIsolated {
                    self?.endHistoryReplay(for: subID)
                }
            }
        )
    }

    @MainActor
    private func subscribeGeoDM(_ channel: GeohashChannel) {
        guard let context else { return }
        let relayManager = relayManager(for: context)
        let expectedGeohash = channel.geohash.lowercased()
        let geoIsolationContext = TorURLSession.IsolationContext.nostrGeo(expectedGeohash)
        guard let identity = try? context.deriveNostrIdentity(forGeohash: expectedGeohash) else { return }
        relayManager.recordDerivedGeohashIdentity(pubkeyHex: identity.publicKeyHex, geohash: expectedGeohash)
        // Opaque random ID + `.nostrGeo` stream isolation: never share a
        // WebSocket or Tor exit circuit between `geoPubkey` and `accountPubkey`.
        let dmSub = Self.makeOpaqueSubscriptionID(prefix: "dm")
        context.setGeoDmSubscriptionID(dmSub)
        if dependencies.isTorReady() {
            SecureLogger.debug("GeoDM: subscribing DMs pub=\(identity.publicKeyHex.prefix(8))… sub=\(dmSub)", category: .nostr)
        }
        let dmFilter = NostrFilter.giftWrapsFor(
            pubkey: identity.publicKeyHex,
            since: Date().addingTimeInterval(-TransportConfig.nostrDMSubscribeLookbackSeconds)
        )
        relayManager.subscribe(
            filter: dmFilter,
            id: dmSub,
            isolationContext: geoIsolationContext,
            handler: { [weak self] giftWrap in
                MainActor.assumeIsolated {
                    self?.inbound.handleGiftWrap(
                        giftWrap,
                        id: identity,
                        geohash: expectedGeohash,
                        outerSignatureAlreadyVerified: true
                    )
                }
            },
            authenticationIdentity: { [weak context] in
                MainActor.assumeIsolated {
                    guard let context,
                          context.geoDmSubscriptionID == dmSub,
                          context.currentGeohash?.lowercased() == expectedGeohash,
                          let current = try? context.deriveNostrIdentity(forGeohash: expectedGeohash),
                          current.publicKeyHex == identity.publicKeyHex else {
                        return nil
                    }
                    return current
                }
            }
        )
    }

    @MainActor
    func sendGeohash(context geoContext: ChatViewModel.GeoOutgoingContext) {
        guard let context else { return }
        let channel = geoContext.channel
        guard Geohash.isValidGeohash(channel.geohash) else { return }
        let canonicalGeohash = channel.geohash.lowercased()
        let event = geoContext.event
        let identity = geoContext.identity

        let targetRelays = dependencies.closestRelays(
            canonicalGeohash,
            TransportConfig.nostrGeoRelayCount
        )

        let relayManager = relayManager(for: context)
        relayManager.recordDerivedGeohashIdentity(pubkeyHex: identity.publicKeyHex, geohash: canonicalGeohash)
        if targetRelays.isEmpty {
            SecureLogger.warning("Geo: no geohash relays available for \(canonicalGeohash); not sending", category: .nostr)
        } else {
            relayManager.sendEvent(
                event,
                to: targetRelays,
                isolationContext: .nostrGeo(canonicalGeohash)
            )
        }

        // Mesh gateway uplink: with no working relay connection, hand the
        // locally signed event to a mesh peer advertising the gateway
        // capability (keys never leave this device — only the finished,
        // signed event travels). Uplink is only ever attempted here, for a
        // freshly composed event, never for received carrier events (loop
        // rule 3 in GatewayService).
        if dependencies.uplinkViaMesh(event, canonicalGeohash),
           gatewayNoticeGeohashes.insert(canonicalGeohash).inserted {
            context.addGeohashSystemMessage(
                String(
                    localized: "system.gateway.sent_via_mesh",
                    defaultValue: "sent via mesh gateway",
                    comment: "System message when a geohash message was handed to a mesh internet gateway because no relay is reachable"
                ),
                geohash: canonicalGeohash
            )
        }

        context.recordGeoParticipant(pubkeyHex: identity.publicKeyHex, seenAt: Date())
        context.registerNostrKeyMapping(identity.publicKeyHex, for: PeerID(nostr: identity.publicKeyHex))
        SecureLogger.debug(
            "GeoTeleport: sent geo message pub=\(identity.publicKeyHex.prefix(8))… teleported=\(geoContext.teleported)",
            category: .nostr
        )

        if geoContext.teleported && context.isGeohashOutsideRegionalChannels(canonicalGeohash) {
            let key = identity.publicKeyHex.lowercased()
            context.markGeoTeleported(key)
            SecureLogger.info(
                "GeoTeleport: mark self teleported key=\(key.prefix(8))… total=\(context.teleportedGeoCount)",
                category: .nostr
            )
        }

        context.recordProcessedEphemeralNostrEvent(event.id)
    }

    @MainActor
    private func endHistoryReplay(for subscriptionID: String) {
        guard replayingGeoSubscriptionID == subscriptionID else { return }
        replayingGeoSubscriptionID = nil
    }

    @MainActor
    func beginGeohashSampling(for geohashes: [String]) {
        guard context != nil else { return }
        if !dependencies.isForeground() {
            endGeohashSampling()
            return
        }

        desiredSamplingGeohashes = Set(geohashes.filter(Geohash.isValidGeohash).map { $0.lowercased() })
        reconcileGeohashSampling()
    }

    @MainActor
    func retryPendingSamplingSubscriptions() {
        reconcileGeohashSamplingIfNeeded()
    }

    @MainActor
    private func reconcileGeohashSamplingIfNeeded() {
        guard let context else { return }
        if !desiredSamplingGeohashes.isEmpty {
            reconcileGeohashSampling()
            return
        }
        // Even if no desired set was recorded via `beginGeohashSampling`,
        // ensure the newly active geohash never keeps a duplicate sampling sub.
        guard let activeLower = context.currentGeohash?.lowercased(),
              !context.geoSamplingSubs.isEmpty else { return }
        let relayManager = relayManager(for: context)
        for (sampleSubID, sampledGH) in context.geoSamplingSubs where sampledGH.lowercased() == activeLower {
            relayManager.unsubscribe(id: sampleSubID)
            context.removeGeoSamplingSub(sampleSubID)
        }
    }

    @MainActor
    private func reconcileGeohashSampling() {
        guard let context else { return }
        if !dependencies.isForeground() {
            clearActiveSamplingSubscriptions()
            return
        }

        let relayManager = relayManager(for: context)
        // Exclude the currently open location channel: it already has an active
        // subscription on the same relays, so sampling it simultaneously doubles
        // Tor traffic and verification work.
        let activeLower = context.currentGeohash?.lowercased()
        let desired = desiredSamplingGeohashes.filter { $0 != activeLower }

        var registeredCurrent = Set<String>()
        var droppedSamplingGeohashes = Set<String>()
        for (subID, gh) in context.geoSamplingSubs {
            let norm = gh.lowercased()
            if !desired.contains(norm) {
                relayManager.unsubscribe(id: subID)
                context.removeGeoSamplingSub(subID)
                if norm != activeLower {
                    droppedSamplingGeohashes.insert(norm)
                }
            } else if !relayManager.hasRegisteredSubscription(id: subID) {
                // Previously dropped while network activation was closed:
                // clear local record so it gets re-registered now.
                context.removeGeoSamplingSub(subID)
            } else {
                registeredCurrent.insert(norm)
            }
        }
        for norm in droppedSamplingGeohashes
        where !context.geoSamplingSubs.values.contains(where: { $0.lowercased() == norm }) {
            relayManager.disconnectIsolationContext(.nostrGeo(norm))
        }

        for gh in desired.subtracting(registeredCurrent) {
            subscribe(gh)
        }
    }

    @MainActor
    func subscribe(_ gh: String) {
        guard let context, Geohash.isValidGeohash(gh) else { return }
        let normalized = gh.lowercased()
        let relayManager = relayManager(for: context)
        let subID = Self.makeOpaqueSubscriptionID(prefix: "sample")
        let filter = NostrFilter.geohashEphemeral(
            normalized,
            since: Date().addingTimeInterval(-TransportConfig.nostrGeohashSampleLookbackSeconds),
            limit: TransportConfig.nostrGeohashSampleLimit
        )
        let subRelays = dependencies.closestRelays(normalized, TransportConfig.nostrGeoRelayCount)
        relayManager.subscribe(
            filter: filter,
            id: subID,
            relayUrls: subRelays,
            isolationContext: .nostrGeo(normalized)
        ) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, Self.eventMatchesGeohash(event, geohash: normalized) else { return }
                self.presence.subscribeNostrEvent(event, gh: normalized)
            }
        }
        // Only record locally if the relay manager actually accepted the REQ
        // (avoids permanently poisoning sampling diff when activation is closed).
        if relayManager.hasRegisteredSubscription(id: subID) {
            context.addGeoSamplingSub(subID, forGeohash: normalized)
        }
    }

    @MainActor
    func endGeohashSampling() {
        desiredSamplingGeohashes.removeAll()
        clearActiveSamplingSubscriptions()
    }

    @MainActor
    private func clearActiveSamplingSubscriptions() {
        guard let context else { return }
        let relayManager = relayManager(for: context)
        let activeLower = context.currentGeohash?.lowercased()
        let sampledGeohashes = Set(context.geoSamplingSubs.values.map { $0.lowercased() })
        for subID in context.clearGeoSamplingSubs() {
            relayManager.unsubscribe(id: subID)
        }
        for gh in sampledGeohashes where gh != activeLower {
            relayManager.disconnectIsolationContext(.nostrGeo(gh))
        }
        presence.clearGeoSamplingEventDedup()
    }

    @MainActor
    func setupNostrMessageHandling() {
        guard let context else { return }
        guard let currentIdentity = context.currentNostrIdentity() else {
            SecureLogger.warning("⚠️ No Nostr identity available for message handling", category: .nostr)
            return
        }

        SecureLogger.debug(
            "🔑 Setting up Nostr subscription for pubkey: \(currentIdentity.publicKeyHex.prefix(16))...",
            category: .nostr
        )

        let filter = Self.accountInboxFilter(pubkey: currentIdentity.publicKeyHex)

        context.nostrRelayManager?.subscribe(
            filter: filter,
            id: "chat-messages",
            isolationContext: .nostrDM,
            handler: { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.inbound.handleNostrMessage(event, outerSignatureAlreadyVerified: true)
                }
            },
            authenticationIdentity: { [weak context] in
                MainActor.assumeIsolated {
                    guard let current = context?.currentNostrIdentity(),
                          current.publicKeyHex == currentIdentity.publicKeyHex else {
                        return nil
                    }
                    return current
                }
            }
        )
        observeDMRelayListInputs()
        publishDMRelayListIfChanged()
    }

    /// NIP-17 senders skip a user with no kind-10050 list, so publish ours: the
    /// relays our inbox reads. Runs at each subscription check (also when relays
    /// connect) and when the privacy mode or the relay settings change. It sends
    /// only a changed list, or one that no relay has accepted yet.
    @MainActor
    func publishDMRelayListIfChanged() {
        guard let context, let identity = context.currentNostrIdentity() else { return }
        let relayManager = relayManager(for: context)
        guard relayManager.isNetworkActivationAllowed else { return }
        let publishRelays = relayManager.defaultRelays
        // Hand-added custom relays are sensitive local routing state; never
        // advertise them publicly in signed kind-10050 events unless the user
        // has explicitly opted in.
        let advertisedRelays: [String] = NostrRelaySettings.shouldPublishCustomRelaysInDMList()
            ? publishRelays
            : NostrRelayManager.builtInRelays.compactMap { NostrRelayURL.normalized($0) }
        dmRelayListPublisher.publishIfChanged(
            identity: identity,
            relays: advertisedRelays,
            mode: PrivacyModeSettings.mode,
            send: { event, completion in
                relayManager.sendEventImmediately(event, to: publishRelays, isolationContext: .nostrDM, completion: completion)
            },
            isStillCurrent: { [weak self] in
                PrivacyModeSettings.mode != .stealth
                    && self?.context?.currentNostrIdentity()?.publicKeyHex == identity.publicKeyHex
            }
        )
    }

    /// Publishes the DM relay list again when the privacy mode or the relay
    /// settings change, because the `chat-messages` subscription stays registered.
    @MainActor
    private func observeDMRelayListInputs() {
        guard dmRelayListInputsObserver == nil else { return }
        let center = NotificationCenter.default
        dmRelayListInputsObserver = center.publisher(for: PrivacyModeSettings.didChangeNotification)
            .merge(with: center.publisher(for: NostrRelaySettings.didChangeNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                // A new main-actor task, so the relay manager applies the new relay
                // settings before the list is built.
                Task { @MainActor [weak self] in
                    self?.publishDMRelayListIfChanged()
                }
            }
    }

    /// The account DM / group gift-wrap filter. Internal so tests can pin the window.
    static func accountInboxFilter(pubkey: String, now: Date = Date()) -> NostrFilter {
        NostrFilter.giftWrapsFor(
            pubkey: pubkey,
            since: now.addingTimeInterval(-TransportConfig.nostrNIP59SubscribeLookbackSeconds),
            limit: TransportConfig.nostrAccountInboxFetchLimit
        )
    }

    /// Re-registers the account DM / group gift-wrap subscription when
    /// `chat-messages` was previously skipped or registered against an empty
    /// relay list (e.g. before default relays opened for a new hybrid group).
    @MainActor
    func ensureNostrMessageHandlingSubscribed() {
        guard let context else { return }
        let relayManager = relayManager(for: context)
        guard !relayManager.hasRegisteredSubscription(id: "chat-messages") else {
            // Relays connected or activation came back: send a DM relay list
            // that no relay has accepted yet.
            publishDMRelayListIfChanged()
            return
        }
        setupNostrMessageHandling()
    }

    @MainActor
    func resetDMRelayListPublisher() {
        dmRelayListPublisher.reset()
    }

    /// Replaces the account DM / group gift-wrap subscription AND any active
    /// geohash DM subscription against the current Nostr identity & device seed
    /// (e.g. after restoring a backup or completing device linking).
    @MainActor
    func replaceNostrMessageHandlingSubscription() {
        guard let context else { return }
        let relayManager = relayManager(for: context)
        context.invalidateCachedGeohashIdentity()
        relayManager.unsubscribe(id: "chat-messages")
        setupNostrMessageHandling()

        if let existingDmSub = context.geoDmSubscriptionID {
            relayManager.unsubscribe(id: existingDmSub)
            context.setGeoDmSubscriptionID(nil)
        }
        guard case .location(let channel) = context.activeChannel else { return }
        if let identity = try? context.deriveNostrIdentity(forGeohash: channel.geohash) {
            let expectedGeohash = channel.geohash.lowercased()
            relayManager.recordDerivedGeohashIdentity(pubkeyHex: identity.publicKeyHex, geohash: expectedGeohash)
            context.recordGeoParticipant(pubkeyHex: identity.publicKeyHex, seenAt: Date())
            let key = identity.publicKeyHex.lowercased()
            if context.isTeleported && context.isGeohashOutsideRegionalChannels(channel.geohash) {
                context.markGeoTeleported(key)
            } else {
                context.clearGeoTeleported(key)
            }
            guard let chatSub = context.geoSubscriptionID,
                  relayManager.hasRegisteredSubscription(id: chatSub) else {
                resubscribeCurrentGeohash()
                return
            }
            let dmSub = Self.makeOpaqueSubscriptionID(prefix: "dm")
            context.setGeoDmSubscriptionID(dmSub)
            let dmFilter = NostrFilter.giftWrapsFor(
                pubkey: identity.publicKeyHex,
                since: Date().addingTimeInterval(-TransportConfig.nostrDMSubscribeLookbackSeconds)
            )
            relayManager.subscribe(
                filter: dmFilter,
                id: dmSub,
                isolationContext: .nostrGeo(expectedGeohash),
                handler: { [weak self] giftWrap in
                    MainActor.assumeIsolated {
                        self?.inbound.handleGiftWrap(
                            giftWrap,
                            id: identity,
                            geohash: channel.geohash,
                            outerSignatureAlreadyVerified: true
                        )
                    }
                },
                authenticationIdentity: { [weak context] in
                    MainActor.assumeIsolated {
                        guard let context,
                              context.geoDmSubscriptionID == dmSub,
                              context.currentGeohash?.lowercased() == expectedGeohash,
                              let current = try? context.deriveNostrIdentity(forGeohash: expectedGeohash),
                              current.publicKeyHex == identity.publicKeyHex else {
                            return nil
                        }
                        return current
                    }
                }
            )
        }
    }
}

/// Publishes this account's NIP-17 DM relay list (kind 10050). It stores a
/// digest of the list only after a relay accepts it, so relays see the event
/// again only when the identity or the relays change, not at each launch. A
/// send that no relay accepts stores nothing, so the next call tries again.
final class DMRelayListPublisher {
    static let digestKey = "bitchat.nostr.dmRelayListDigest"

    private let defaults: UserDefaults
    /// The digest of the list being sent, so overlapping calls send it once.
    private var digestInFlight: String?
    private var resetGeneration: UInt64 = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    @MainActor
    func reset() {
        resetGeneration &+= 1
        digestInFlight = nil
        defaults.removeObject(forKey: Self.digestKey)
    }

    @MainActor
    func resetForPanic() {
        reset()
    }

    /// `send` reports whether at least one relay accepted the event (NIP-01 `OK`).
    /// `isStillCurrent` runs when the send ends: if the identity changed or Stealth
    /// Mode came on in the meantime, the digest is not stored.
    @MainActor
    func publishIfChanged(
        identity: NostrIdentity,
        relays: [String],
        mode: PrivacyMode,
        send: (NostrEvent, @escaping (Bool) -> Void) -> Void,
        isStillCurrent: @escaping () -> Bool
    ) {
        guard let update = Self.update(
            identity: identity,
            relays: relays,
            mode: mode,
            lastDigest: defaults.string(forKey: Self.digestKey)
        ), update.digest != digestInFlight else { return }
        let generation = resetGeneration
        digestInFlight = update.digest
        send(update.event) { [weak self] accepted in
            guard let self else { return }
            if self.resetGeneration == generation, self.digestInFlight == update.digest {
                self.digestInFlight = nil
            }
            if accepted && self.resetGeneration == generation && isStillCurrent() {
                self.defaults.set(update.digest, forKey: Self.digestKey)
            }
        }
    }

    /// The kind-10050 event to publish and a digest of what it lists, or nil in
    /// Stealth Mode, with no relays, or when a relay already accepted this list.
    static func update(
        identity: NostrIdentity,
        relays: [String],
        mode: PrivacyMode,
        lastDigest: String?
    ) -> (event: NostrEvent, digest: String)? {
        guard mode != .stealth, !relays.isEmpty else { return nil }
        let listed = identity.publicKeyHex + "|" + relays.joined(separator: ",")
        let digest = Data(SHA256.hash(data: Data(listed.utf8))).hexEncodedString()
        guard digest != lastDigest,
              let event = try? NostrProtocol.createDMRelayListEvent(relayURLs: relays, senderIdentity: identity) else {
            return nil
        }
        return (event, digest)
    }
}
