import BitNostrCore
import BitFoundation
import Combine
import CryptoKit
import Foundation
import Observation

/// Feature model for private (direct) conversations.
///
/// Reads the single-writer `@Observable` `ConversationStore` and per-peer
/// `@Observable` `Conversation` objects directly (no mirror properties or
/// Combine bridges), so messages in an open DM never invalidate unread badges
/// and background DMs never invalidate the open DM timeline.
@Observable
@MainActor
final class PrivateInboxModel {
    var selectedPeerID: PeerID? {
        conversations.selectedPrivatePeerID
    }

    var unreadPeerIDs: Set<PeerID> {
        conversations.unreadDirectRoutingPeerIDs()
    }

    var hasUnreadConversations: Bool {
        conversations.hasUnreadDirectConversations
    }

    /// Session-scoped unread anchor for the currently open DM/group so the
    /// message list can show an unread divider and land on the first unread row.
    var activeSessionUnreadAnchor: ConversationStore.SessionUnreadAnchor? {
        conversations.activeSessionUnreadAnchor
    }

    /// Monotonic token incremented when an open private timeline needs to
    /// re-land (notification tap or async history restore finishing).
    var landingRequestToken: UInt64 {
        conversations.privateLandingRequestToken
    }

    @ObservationIgnored private let conversations: ConversationStore

    init(conversations: ConversationStore) {
        self.conversations = conversations
    }

    func unreadAnchorMessageID(for peerID: PeerID?) -> String? {
        guard let peerID,
              let anchor = activeSessionUnreadAnchor,
              anchor.conversationID == .directPeer(peerID) else {
            return nil
        }
        return anchor.firstUnreadMessageID
    }

    func clearUnreadAnchor(for peerID: PeerID?) {
        guard let peerID else { return }
        conversations.clearSessionUnreadAnchor(for: .directPeer(peerID))
    }

    func timelineRevision(for peerID: PeerID?) -> UInt64 {
        guard let peerID else { return 0 }
        return conversationForRead(peerID: peerID)?.timelineRevision ?? 0
    }

    func messages(for peerID: PeerID?) -> [BitchatMessage] {
        guard let peerID else { return [] }
        return conversationForRead(peerID: peerID)?.messages ?? []
    }

    private func conversationForRead(peerID: PeerID) -> Conversation? {
        if let conversation = conversations.conversationsByID[.directPeer(peerID)] {
            return conversation
        }
        // Conversation not yet created: observe `conversationIDs` only until
        // it exists so the first append switches to per-conversation tracking.
        _ = conversations.conversationIDs
        return nil
    }
}

enum PrivateConversationAvailability: Equatable {
    case bluetoothConnected
    case meshReachable
    case nostrAvailable
    case nostrQueued
    case offline
}

enum ContactAvailability: Equatable {
    case bluetoothConnected
    case meshReachable
    case nostrAvailable
    case nostrQueued
    case bridged
    case offline
}

struct ContactProfileSummary: Equatable {
    let conversationPeerID: PeerID?
    let displayName: String
    /// Public/announced handle suitable for `@mention`, `/hug`, and `/slap`
    /// (never the user's private local alias).
    let mentionName: String
    let availability: ContactAvailability
    let isGeoPeer: Bool
    let isBridgedPeer: Bool
    let nostrPubkeyHex: String?
    var geoChannelGeohash: String? = nil
    let canDirectMessage: Bool
    let canBlock: Bool
    let hasDirectConversation: Bool

    var npub: String? {
        guard let nostrPubkeyHex,
              let keyData = Data(hexString: nostrPubkeyHex),
              keyData.count == 32 else {
            return nil
        }
        return try? Bech32.encode(hrp: "npub", data: keyData)
    }
}

struct PrivateConversationHeaderState: Equatable {
    let conversationPeerID: PeerID
    let headerPeerID: PeerID
    let displayName: String
    let availability: PrivateConversationAvailability
    let encryptionStatus: EncryptionStatus?
    /// True when the peer's Noise identity fingerprint is verified, even while
    /// currently talking over Nostr or offline (no live BLE Noise session).
    var isVerified: Bool = false
    var groupMeshReachableCount: Int = 0
    var groupNostrReachableCount: Int = 0
    var groupNostrQueuedCount: Int = 0
    var groupOtherMemberCount: Int = 0

    /// Group chats have no single peer identity behind the header: no
    /// fingerprint screen, no per-peer encryption badge.
    var isGroupConversation: Bool {
        conversationPeerID.isGroup
    }
}

@Observable
@MainActor
final class PrivateConversationModel {
    var selectedPeerID: PeerID? {
        conversations.selectedPrivatePeerID
    }
    private(set) var selectedHeaderState: PrivateConversationHeaderState?
    private(set) var settingsRevision: UInt64 = 0
    /// Tracked revision read by `group(for:)` and `sharedGroups(for:)` so open
    /// `GroupInfoSheet` and `ContactDetailSheet` views invalidate under
    /// `@Observable` whenever `groupStore.groups` updates.
    private var groupRevision: UInt64 = 0
    /// Tracked revision read by `contactProfileSummary(for:...)` so an open
    /// `ContactDetailSheet` refreshes live even when no DM is currently selected.
    private var contactStatusRevision: UInt64 = 0

    @ObservationIgnored private let chatViewModel: ChatViewModel
    @ObservationIgnored private let conversations: ConversationStore
    @ObservationIgnored private let locationChannelsModel: LocationChannelsModel
    @ObservationIgnored private let peerIdentityStore: PeerIdentityStore
    @ObservationIgnored private let favoritesService: FavoritesPersistenceService
    @ObservationIgnored private let pttPreferences: PTTPreferences
    @ObservationIgnored private let pushWakeupService: PushWakeupService
    @ObservationIgnored private let nostrIdentityBridge: NostrIdentityBridge
    @ObservationIgnored private let nostrRelayManager: NostrRelayManager
    @ObservationIgnored private let geohashPresenceService: GeohashPresenceService
    @ObservationIgnored private let networkActivationService: NetworkActivationService
    @ObservationIgnored private let linkingService: DeviceLinkingService
    @ObservationIgnored private let verificationService: VerificationService
    @ObservationIgnored private let triBandRadioCoordinator: TriBandRadioCoordinator
    @ObservationIgnored private let notificationCenter: NotificationCenter
    @ObservationIgnored private let hasLinkedDevicesProvider: @MainActor () -> Bool
    @ObservationIgnored private var lastObservedPrimaryReplacementGeneration: UInt64
    @ObservationIgnored private var lastObservedSeedReplacementGeneration: UInt64
    @ObservationIgnored private var lastObservedPrimaryPublicKeyHex: String?
    @ObservationIgnored private var lastObservedDeviceSeedFingerprint: String?
    @ObservationIgnored private let nostrFollowsStore: NostrFollowsStore
    @ObservationIgnored private let nostrProfileStore: NostrProfileStore
    @ObservationIgnored private let prekeyBundleStore: PrekeyBundleStore
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    @ObservationIgnored private var observations = Set<ObservationToken>()

    init(
        chatViewModel: ChatViewModel,
        conversations: ConversationStore,
        locationChannelsModel: LocationChannelsModel? = nil,
        peerIdentityStore: PeerIdentityStore? = nil,
        favoritesService: FavoritesPersistenceService? = nil,
        pttPreferences: PTTPreferences? = nil,
        pushWakeupService: PushWakeupService? = nil,
        nostrIdentityBridge: NostrIdentityBridge? = nil,
        nostrRelayManager: NostrRelayManager? = nil,
        geohashPresenceService: GeohashPresenceService? = nil,
        networkActivationService: NetworkActivationService? = nil,
        linkingService: DeviceLinkingService? = nil,
        verificationService: VerificationService? = nil,
        triBandRadioCoordinator: TriBandRadioCoordinator? = nil,
        notificationCenter: NotificationCenter = .default,
        hasLinkedDevicesProvider: (@MainActor () -> Bool)? = nil,
        nostrFollowsStore: NostrFollowsStore? = nil,
        nostrProfileStore: NostrProfileStore? = nil,
        prekeyBundleStore: PrekeyBundleStore? = nil
    ) {
        self.chatViewModel = chatViewModel
        self.conversations = conversations
        self.locationChannelsModel = locationChannelsModel ?? LocationChannelsModel()
        self.peerIdentityStore = peerIdentityStore ?? chatViewModel.peerIdentityStore
        self.favoritesService = favoritesService ?? .shared
        self.pttPreferences = pttPreferences ?? .shared
        self.pushWakeupService = pushWakeupService ?? .shared
        let resolvedIdentityBridge = nostrIdentityBridge ?? .shared
        self.nostrIdentityBridge = resolvedIdentityBridge
        self.nostrRelayManager = nostrRelayManager ?? .shared
        self.geohashPresenceService = geohashPresenceService ?? .shared
        self.lastObservedPrimaryReplacementGeneration = resolvedIdentityBridge.currentPrimaryIdentityReplacementGeneration
        self.lastObservedSeedReplacementGeneration = resolvedIdentityBridge.currentDeviceSeedReplacementGeneration
        self.lastObservedPrimaryPublicKeyHex = resolvedIdentityBridge.existingNostrIdentityIfPresent()?.publicKeyHex.lowercased()
        self.lastObservedDeviceSeedFingerprint = resolvedIdentityBridge.exportDeviceSeedIfPresent()?.sha256Fingerprint()
        self.networkActivationService = networkActivationService ?? .shared
        let resolvedLinkingService = linkingService ?? .shared
        self.linkingService = resolvedLinkingService
        self.verificationService = verificationService ?? .shared
        self.triBandRadioCoordinator = triBandRadioCoordinator ?? .shared
        self.notificationCenter = notificationCenter
        self.hasLinkedDevicesProvider = hasLinkedDevicesProvider ?? { resolvedLinkingService.hasLinkedDevices }
        self.nostrFollowsStore = nostrFollowsStore ?? .shared
        self.nostrProfileStore = nostrProfileStore ?? .shared
        self.prekeyBundleStore = prekeyBundleStore ?? .shared
        let initialPeerID = conversations.selectedPrivatePeerID
        self.selectedHeaderState = initialPeerID.flatMap { peerID in
            makeHeaderState(for: peerID)
        }

        _ = refreshMultiDeviceSelfCopySync()
        bind()
    }

    func openConversation(for peerID: PeerID) {
        if peerID.isGeoChat {
            guard let full = chatViewModel.fullNostrHex(forSenderPeerID: peerID) else { return }
            chatViewModel.startGeohashDM(withPubkeyHex: full)
        } else {
            chatViewModel.startPrivateChat(with: peerID)
        }

        refreshSelectedConversation()
    }

    func endConversation() {
        chatViewModel.endPrivateChat()
        refreshSelectedConversation()
    }

    func markMessagesAsRead(from peerID: PeerID) {
        chatViewModel.markPrivateMessagesAsRead(from: peerID)
    }

    func disappearingTimer(for peerID: PeerID) -> DisappearingTimer {
        _ = settingsRevision
        return chatViewModel.disappearingTimer(for: peerID)
    }

    func allowsEncryptedMediaDiskCache(for peerID: PeerID) -> Bool {
        _ = settingsRevision
        _ = contactStatusRevision
        return chatViewModel.allowsEncryptedMediaDiskCache(for: peerID)
    }

    func setDisappearingTimer(_ timer: DisappearingTimer, for peerID: PeerID) {
        chatViewModel.setDisappearingTimer(timer, for: peerID)
        settingsRevision &+= 1
    }

    // MARK: - Group Management

    func group(for peerID: PeerID) -> BitchatGroup? {
        _ = groupRevision
        return chatViewModel.groupStore.group(for: peerID)
    }

    var groupStore: GroupStore {
        chatViewModel.groupStore
    }

    var myNoiseFingerprint: String {
        chatViewModel.myNoiseFingerprint()
    }

    func inviteMember(peerID: PeerID, into groupPeerID: PeerID) -> CommandResult {
        let result = chatViewModel.groupCoordinator.inviteMember(peerID: peerID, into: groupPeerID)
        refreshSelectedConversation()
        return result
    }

    func removeMember(fingerprint: String, from groupPeerID: PeerID) -> CommandResult {
        let result = chatViewModel.groupCoordinator.removeMember(fingerprint: fingerprint, from: groupPeerID)
        refreshSelectedConversation()
        return result
    }

    func promoteCoAdmin(fingerprint: String, in groupPeerID: PeerID) -> Bool {
        let ok = chatViewModel.groupCoordinator.promoteCoAdmin(fingerprint: fingerprint, in: groupPeerID)
        refreshSelectedConversation()
        return ok
    }

    func demoteCoAdmin(fingerprint: String, in groupPeerID: PeerID) -> Bool {
        let ok = chatViewModel.groupCoordinator.demoteCoAdmin(fingerprint: fingerprint, in: groupPeerID)
        refreshSelectedConversation()
        return ok
    }

    func sendCrewLocationBeacon(_ beacon: CrewLocationBeacon, to groupPeerID: PeerID) {
        chatViewModel.groupCoordinator.sendCrewLocationBeacon(beacon, to: groupPeerID)
    }

    func sendCrewCheckIn(_ status: CrewCheckInStatus, location: CrewLocationBeacon?, to groupPeerID: PeerID) {
        chatViewModel.groupCoordinator.sendCrewCheckIn(status, location: location, to: groupPeerID)
    }

    func crewInviteURL(for group: BitchatGroup) -> URL? {
        guard let nostrID = try? nostrIdentityBridge.getCurrentNostrIdentity() else {
            return nil
        }
        let noisePub = chatViewModel.myNoisePublicKey()
        let signingPub = chatViewModel.mySigningPublicKey()
        guard noisePub.count == 32, signingPub.count == 32,
              let invite = CrewInvite.makeSigned(
                  group: group,
                  inviterNickname: chatViewModel.nickname,
                  inviterNoisePublicKey: noisePub,
                  inviterSigningPublicKey: signingPub,
                  inviterNostrIdentity: nostrID,
                  signWithEd25519: { [chatViewModel] in chatViewModel.meshService.noiseSignData($0) }
              ) else {
            return nil
        }
        return invite.universalURL
    }

    @discardableResult
    func refreshMultiDeviceSelfCopySync() -> Bool {
        let linkedDevicesProvider = hasLinkedDevicesProvider
        chatViewModel.installMultiDeviceSelfCopyPolicy(hasLinkedDevices: linkedDevicesProvider)
        settingsRevision &+= 1
        return linkedDevicesProvider()
            && PrivacyModeSettings.shouldPersistPrivateHistory(in: chatViewModel.userDefaults)
    }

    func bindComposerDraft(_ draftModel: ComposerDraftModel) {
        draftModel.bindIdentityChangeReset(
            source: chatViewModel,
            notificationCenter: notificationCenter
        )
    }

    func bindSharedContentImport(_ sharedContentImportModel: SharedContentImportModel) {
        sharedContentImportModel.bindIdentityChangeReset(
            source: chatViewModel,
            notificationCenter: notificationCenter
        )
    }

    func reloadIdentityAfterRestore(
        previousNostrIdentity: NostrIdentity? = nil,
        didReplaceIdentity: Bool? = nil
    ) {
        chatViewModel.messageRouter.clearPendingFavoriteNotifications()
        chatViewModel.nostrCoordinator.inbound.invalidateInFlightDecrypts()
        NostrProtocol.clearCachedSharedKeys()

        let currentNostrIdentity = try? nostrIdentityBridge.getCurrentNostrIdentity()
        let nostrIdentityChanged = previousNostrIdentity.flatMap { previous in
            currentNostrIdentity.map { current in
                previous.publicKeyHex.lowercased() != current.publicKeyHex.lowercased()
                    || previous.privateKey != current.privateKey
            }
        } ?? false
        let primaryReplacementGeneration = nostrIdentityBridge.currentPrimaryIdentityReplacementGeneration
        let seedReplacementGeneration = nostrIdentityBridge.currentDeviceSeedReplacementGeneration
        let currentPrimaryKeyHex = currentNostrIdentity?.publicKeyHex.lowercased()
        let currentDeviceSeedFingerprint = nostrIdentityBridge.exportDeviceSeedIfPresent()?.sha256Fingerprint()
        let generationReplacedPrimary = primaryReplacementGeneration != lastObservedPrimaryReplacementGeneration
        let generationReplacedSeed = seedReplacementGeneration != lastObservedSeedReplacementGeneration
        let bridgeReplacedPrimaryIdentity: Bool
        if generationReplacedPrimary,
           let lastObservedPrimaryPublicKeyHex,
           let currentPrimaryKeyHex {
            bridgeReplacedPrimaryIdentity = lastObservedPrimaryPublicKeyHex != currentPrimaryKeyHex
        } else {
            bridgeReplacedPrimaryIdentity = generationReplacedPrimary
        }
        let bridgeReplacedDeviceSeed: Bool
        if generationReplacedSeed,
           let lastObservedDeviceSeedFingerprint {
            bridgeReplacedDeviceSeed = lastObservedDeviceSeedFingerprint != currentDeviceSeedFingerprint
        } else {
            bridgeReplacedDeviceSeed = generationReplacedSeed
        }
        lastObservedPrimaryReplacementGeneration = primaryReplacementGeneration
        lastObservedSeedReplacementGeneration = seedReplacementGeneration
        if let currentPrimaryKeyHex {
            lastObservedPrimaryPublicKeyHex = currentPrimaryKeyHex
        } else if generationReplacedPrimary {
            lastObservedPrimaryPublicKeyHex = nil
        }
        if let currentDeviceSeedFingerprint {
            lastObservedDeviceSeedFingerprint = currentDeviceSeedFingerprint
        } else if generationReplacedSeed {
            lastObservedDeviceSeedFingerprint = nil
        }

        let primaryIdentityChanged = (didReplaceIdentity == true) || nostrIdentityChanged || bridgeReplacedPrimaryIdentity || hasNoiseOrSigningKeyChange()
        if primaryIdentityChanged {
            chatViewModel.commandProcessor.cancelInFlightPayTasks()
            chatViewModel.abortActiveVoiceCaptures()
            chatViewModel.messageRouter.wipeOutbox()
            chatViewModel.mediaTransferCoordinator.resetForPanic()
            chatViewModel.liveVoiceCoordinator.resetForPanic()
            // Fence the push extension before Notification Center is emptied, so
            // a push that is still being decrypted for the old identity cannot
            // show its alert after the clear.
            chatViewModel.resetLocalUIAndPushExtensionForIdentityChange(notificationCenter: notificationCenter)
            chatViewModel.notificationService.clearAllNotificationsForPanic()
            chatViewModel.cancelAllLegacyPrivateMediaConsents()
            chatViewModel.privateConversationCoordinator.resetForPanic()
            chatViewModel.groupCoordinator.resetForPanic()
            chatViewModel.nostrPeerRouteStore.wipe()
            chatViewModel.encryptedHistoryStore.wipe()
            chatViewModel.endPrivateChat()
            conversations.clearAll()
            MessageRenderCache.shared.resetForPanic()
            InboxPinnedChats.clear()
            InboxMutedChats.clear()
            BridgeCourierService.shared.wipe()
            CourierStore.shared.wipe()
            _ = BoardStore.shared.wipe()
            _ = BlossomMediaService.shared.resetForPanic()
            BLEIncomingFileStore.activeForLifecycle?.clearAllMedia()
            if !TestEnvironment.isRunningTests {
                _ = GossipMessageArchive.wipeDefault()
            }
            GatewayService.shared.resetSessionForIdentityChange()
            nostrRelayManager.resetOutboundQueuesAndDerivedIdentitiesForIdentityChange()
            if let vmRelayManager = chatViewModel.nostrRelayManager,
               vmRelayManager !== nostrRelayManager {
                vmRelayManager.resetOutboundQueuesAndDerivedIdentitiesForIdentityChange()
            }
            CrewRadarStore.shared.wipe()
            triBandRadioCoordinator.resetForIdentityChange()
            LocationStateManager.shared.setCrewCoordinateCaptureEnabled(false)
            chatViewModel.clearNostrKeyMappingsForPanic()
            NostrPeerInteropStore.shared.resetForPanic()
            NostrTransport.sharedAckPacer.resetForPanic()
            chatViewModel.clearReadReceiptsForPanic()
            chatViewModel.cancelPendingHistoryAndExpirationTasks()
            chatViewModel.clearGeoDeliveryAcksForPanic()
            chatViewModel.deduplicationService.clearAll()
            chatViewModel.clearIdentityStore()
            chatViewModel.peerIdentityStore.clearAll()
            if peerIdentityStore !== chatViewModel.peerIdentityStore {
                peerIdentityStore.clearAll()
            }
            LocalWebOfTrustService.shared.resetForPanic()
            chatViewModel.unifiedPeerService.resetForPanic()
            chatViewModel.allPeers = []
            chatViewModel.peerIndex.removeAll(keepingCapacity: false)
            verificationService.resetForPanic()
            chatViewModel.verificationCoordinator.resetForPanic()
            PTTSettings.clearChatAutoListenPolicies()
            nostrFollowsStore.clearExplicitFollows()
            nostrProfileStore.resetForPanic()
            prekeyBundleStore.wipe()
            if let ble = chatViewModel.meshService as? BLEService,
               ble.prekeyBundleStore !== prekeyBundleStore {
                ble.prekeyBundleStore.wipe()
            }
            chatViewModel.userDefaults.removeObject(forKey: DMRelayListPublisher.digestKey)
            chatViewModel.nostrCoordinator.subscriptions.resetDMRelayListPublisher()
            settingsRevision &+= 1
        }
        if primaryIdentityChanged || bridgeReplacedDeviceSeed {
            BridgeService.shared.resetSessionForIdentityChange(
                preserveTimelineReconciliationState: !primaryIdentityChanged,
                preservePeerUplinks: !primaryIdentityChanged
            )
            geohashPresenceService.resetForIdentityChange()
            if !primaryIdentityChanged {
                GatewayService.shared.pruneRetiredSeedOwnUplinks(
                    retainedPrimaryPublicKeyHex: currentPrimaryKeyHex
                )
                let isPreservedPeerUplink: (String) -> Bool = {
                    GatewayService.shared.hasPublishedPeerCarriedUplink(eventID: $0)
                        || BridgeService.shared.hasPublishedPeerCarriedUplink(eventID: $0)
                }
                nostrRelayManager.resetDerivedGeohashStateForSeedChange(
                    retainedPrimaryPublicKeyHex: currentPrimaryKeyHex,
                    isPreservedPeerCarriedEventID: isPreservedPeerUplink
                )
                if let vmRelayManager = chatViewModel.nostrRelayManager,
                   vmRelayManager !== nostrRelayManager {
                    vmRelayManager.resetDerivedGeohashStateForSeedChange(
                        retainedPrimaryPublicKeyHex: currentPrimaryKeyHex,
                        isPreservedPeerCarriedEventID: isPreservedPeerUplink
                    )
                }
                chatViewModel.clearGeoDeliveryAcksForPanic()
            }
            LocationNotesDependencies.clearCachedIdentitiesForPanic()
            LocationNotesPool.shared.resetForIdentityChange()
            HomeFeedManager.shared.resetForIdentityChange()
            chatViewModel.participantTracker.clear()
            chatViewModel.locationPresenceStore.clearGeoNicknames()
            chatViewModel.locationPresenceStore.clearTeleportedGeo()
        }
        chatViewModel.invalidateCachedGeohashIdentity()
        if let ble = chatViewModel.meshService as? BLEService {
            ble.reloadIdentityFromKeychain()
        }
        if primaryIdentityChanged {
            chatViewModel.unifiedPeerService.refreshPeers()
            let refreshedPeers = chatViewModel.unifiedPeerService.peers
            var uniquePeers: [PeerID: BitchatPeer] = [:]
            uniquePeers.reserveCapacity(refreshedPeers.count)
            for peer in refreshedPeers where uniquePeers[peer.peerID] == nil {
                uniquePeers[peer.peerID] = peer
            }
            chatViewModel.allPeers = refreshedPeers
            chatViewModel.peerIndex = uniquePeers
        }
        chatViewModel.invalidateEncryptionCache()
        for peerID in Array(peerIdentityStore.encryptionStatuses.keys) {
            chatViewModel.updateEncryptionStatus(for: peerID)
        }
        chatViewModel.updateEncryptionStatusForPeers()
        BridgeCourierService.shared.refresh()
        chatViewModel.syncDirectNostrRoutes()
        chatViewModel.nostrCoordinator.subscriptions.replaceNostrMessageHandlingSubscription()
        _ = refreshMultiDeviceSelfCopySync()
        pushWakeupService.syncExtensionBridgeIfAvailable()
        let pushService = pushWakeupService
        Task {
            await pushService.handleIdentityReplaced(previousIdentity: previousNostrIdentity)
        }
        refreshSelectedConversation()
    }

    private func hasNoiseOrSigningKeyChange() -> Bool {
        guard let ble = chatViewModel.meshService as? BLEService else { return false }

        func publicKeyChanged(
            currentPublicKey: Data,
            isEphemeralCurrentKey: Bool,
            keychainAccount: String,
            derivePublicKey: (Data) throws -> Data
        ) -> Bool {
            guard !isEphemeralCurrentKey,
                  !currentPublicKey.isEmpty,
                  case .success(let rawPrivateKey) = ble.keychain.getIdentityKeyWithResult(forKey: keychainAccount),
                  let restoredPublicKey = try? derivePublicKey(rawPrivateKey) else {
                return false
            }
            return restoredPublicKey != currentPublicKey
        }

        return publicKeyChanged(
            currentPublicKey: ble.noiseStaticPublicKeyData(),
            isEphemeralCurrentKey: ble.hasEphemeralStaticIdentityKey,
            keychainAccount: "noiseStaticKey",
            derivePublicKey: { try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: $0).publicKey.rawRepresentation }
        ) || publicKeyChanged(
            currentPublicKey: ble.noiseSigningPublicKeyData(),
            isEphemeralCurrentKey: ble.hasEphemeralSigningKey,
            keychainAccount: "ed25519SigningKey",
            derivePublicKey: { try Curve25519.Signing.PrivateKey(rawRepresentation: $0).publicKey.rawRepresentation }
        )
    }

    func leaveGroup(peerID: PeerID) -> CommandResult {
        let result = chatViewModel.groupCoordinator.leaveGroup(peerID: peerID)
        refreshSelectedConversation()
        return result
    }

    // MARK: - Contact Detail Helpers

    func contactProfileSummary(
        for peerID: PeerID,
        conversationPeerID explicitConversationPeerID: PeerID? = nil,
        fallbackDisplayName: String? = nil
    ) -> ContactProfileSummary {
        _ = contactStatusRevision
        _ = settingsRevision

        let trimmedFallback = fallbackDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyFallback = (trimmedFallback?.isEmpty == false) ? trimmedFallback : nil

        if peerID.isBridge {
            let bridgedName = nonEmptyFallback ?? peerID.bare
            return ContactProfileSummary(
                conversationPeerID: nil,
                displayName: bridgedName,
                mentionName: bridgedName,
                availability: .bridged,
                isGeoPeer: false,
                isBridgedPeer: true,
                nostrPubkeyHex: nil,
                canDirectMessage: false,
                canBlock: false,
                hasDirectConversation: false
            )
        }

        let isGeoPeer = peerID.isGeoDM || peerID.isGeoChat
        if isGeoPeer {
            let fullHex = chatViewModel.fullNostrHex(forSenderPeerID: peerID)
            let activeGeohash: String? = {
                if case .location(let channel) = locationChannelsModel.selectedChannel {
                    return channel.geohash
                }
                return nil
            }()
            let convPeerID: PeerID? = {
                if let explicitConversationPeerID, !explicitConversationPeerID.isGroup, explicitConversationPeerID.isGeoDM {
                    return explicitConversationPeerID
                }
                if peerID.isGeoDM { return peerID }
                guard let fullHex, let activeGeohash else { return nil }
                return PeerID(nostr_: fullHex, geohash: activeGeohash)
            }()
            let resolvedGeoName = chatViewModel.geohashDisplayName(for: peerID)
            let displayName: String
            if !resolvedGeoName.isEmpty && resolvedGeoName != peerID.bare {
                displayName = resolvedGeoName
            } else if let nonEmptyFallback {
                displayName = nonEmptyFallback
            } else if !resolvedGeoName.isEmpty {
                displayName = resolvedGeoName
            } else {
                displayName = String(localized: "common.unknown", comment: "Fallback label for unknown peer")
            }
            let availability: ContactAvailability = chatViewModel.isNostrDMRelayConnected() ? .nostrAvailable : .nostrQueued
            let hasDirect = convPeerID.map { !(conversations.conversationsByID[.directPeer($0)]?.messages.isEmpty ?? true) } ?? false
            return ContactProfileSummary(
                conversationPeerID: convPeerID,
                displayName: displayName,
                mentionName: displayName,
                availability: availability,
                isGeoPeer: true,
                isBridgedPeer: false,
                nostrPubkeyHex: fullHex,
                geoChannelGeohash: activeGeohash,
                canDirectMessage: peerID.isGeoDM || fullHex != nil,
                canBlock: fullHex != nil,
                hasDirectConversation: hasDirect
            )
        }

        let headerPeerID = chatViewModel.getShortIDForNoiseKey(peerID)
        let convPeerID: PeerID = {
            if let explicitConversationPeerID, !explicitConversationPeerID.isGroup {
                return explicitConversationPeerID
            }
            if conversations.conversationsByID[.directPeer(peerID)] != nil {
                return peerID
            }
            if conversations.conversationsByID[.directPeer(headerPeerID)] != nil {
                return headerPeerID
            }
            return peerID
        }()
        let peer = chatViewModel.getPeer(byID: headerPeerID)
        let unknownFallback = String(localized: "common.unknown", comment: "Fallback label for unknown peer")
        let resolvedName = resolveDisplayName(for: convPeerID, headerPeerID: headerPeerID, peer: peer)
        let displayName = (resolvedName == unknownFallback ? nil : resolvedName) ?? nonEmptyFallback ?? resolvedName
        let mentionName = resolveAnnouncedNickname(
            headerPeerID: headerPeerID,
            fallbackDisplayName: nonEmptyFallback
        ) ?? displayName
        let availability: ContactAvailability = {
            switch resolveAvailability(for: headerPeerID, peer: peer) {
            case .bluetoothConnected: return .bluetoothConnected
            case .meshReachable: return .meshReachable
            case .nostrAvailable: return .nostrAvailable
            case .nostrQueued: return .nostrQueued
            case .offline: return .offline
            }
        }()
        let hasFingerprint = chatViewModel.getFingerprint(for: headerPeerID) != nil
            || chatViewModel.getFingerprint(for: peerID) != nil
        let hasDirect = !(conversations.conversationsByID[.directPeer(convPeerID)]?.messages.isEmpty ?? true)

        return ContactProfileSummary(
            conversationPeerID: convPeerID,
            displayName: displayName,
            mentionName: mentionName,
            availability: availability,
            isGeoPeer: false,
            isBridgedPeer: false,
            nostrPubkeyHex: nil,
            canDirectMessage: true,
            canBlock: hasFingerprint,
            hasDirectConversation: hasDirect
        )
    }

    private func favoriteStatus(for headerPeerID: PeerID) -> FavoritesPersistenceService.FavoriteRelationship? {
        headerPeerID.noiseKey.flatMap {
            favoritesService.getFavoriteStatus(for: $0)
        } ?? favoritesService.getFavoriteStatus(forPeerID: headerPeerID)
    }

    private func resolveAnnouncedNickname(
        headerPeerID: PeerID,
        fallbackDisplayName: String?
    ) -> String? {
        if let announced = chatViewModel.meshService.peerNickname(peerID: headerPeerID), !announced.isEmpty {
            return announced
        }
        if let fallbackDisplayName, !fallbackDisplayName.isEmpty {
            return fallbackDisplayName
        }
        if let favorite = favoriteStatus(for: headerPeerID), !favorite.peerNickname.isEmpty {
            return favorite.peerNickname
        }
        if let fingerprint = chatViewModel.getFingerprint(for: headerPeerID),
           let social = chatViewModel.identityManager.getSocialIdentity(for: fingerprint),
           !social.claimedNickname.isEmpty {
            return social.claimedNickname
        }
        if headerPeerID.id.count == 16 {
            let candidates = chatViewModel.identityManager.getCryptoIdentitiesByPeerIDPrefix(headerPeerID)
            if let identity = candidates.first,
               let social = chatViewModel.identityManager.getSocialIdentity(for: identity.fingerprint),
               !social.claimedNickname.isEmpty {
                return social.claimedNickname
            }
        } else if let noiseKey = headerPeerID.noiseKey {
            let fingerprint = noiseKey.sha256Fingerprint()
            if let social = chatViewModel.identityManager.getSocialIdentity(for: fingerprint),
               !social.claimedNickname.isEmpty {
                return social.claimedNickname
            }
        }
        return nil
    }

    func sharedGroups(for peerID: PeerID) -> [BitchatGroup] {
        _ = groupRevision
        guard let fingerprint = chatViewModel.getFingerprint(for: peerID) else { return [] }
        return chatViewModel.groupStore.groups.filter { group in
            group.members.contains(where: { $0.fingerprint == fingerprint })
        }
    }

    func isMuted(for peerID: PeerID) -> Bool {
        _ = settingsRevision
        return chatViewModel.isConversationMuted(for: peerID)
    }

    func toggleMute(for peerID: PeerID) {
        chatViewModel.toggleConversationMute(for: peerID)
        settingsRevision &+= 1
    }

    func autoListenPolicyKey(for peerID: PeerID) -> String {
        chatViewModel.autoListenPolicyKey(for: peerID)
    }

    func autoListenPolicy(for peerID: PeerID) -> PTTAutoListenPolicy {
        _ = settingsRevision
        return pttPreferences.chatAutoListenPolicy(
            for: chatViewModel.autoListenPolicyKey(for: peerID),
            fallbackKeys: chatViewModel.autoListenPolicyFallbackKeys(for: peerID)
        )
    }

    func setAutoListenPolicy(_ policy: PTTAutoListenPolicy, for peerID: PeerID) {
        pttPreferences.setChatAutoListenPolicy(
            policy,
            for: chatViewModel.autoListenPolicyKey(for: peerID),
            clearingLegacyKeys: chatViewModel.autoListenPolicyFallbackKeys(for: peerID)
        )
        settingsRevision &+= 1
    }

    func isBlocked(peerID: PeerID) -> Bool {
        _ = settingsRevision
        if peerID.isGeoDM || peerID.isGeoChat,
           let hex = chatViewModel.fullNostrHex(forSenderPeerID: peerID) {
            return chatViewModel.isGeohashUserBlocked(pubkeyHexLowercased: hex)
        }
        return chatViewModel.isPeerBlocked(peerID)
    }

    func toggleBlock(for peerID: PeerID, displayName: String, target: ConversationTarget? = nil) {
        if isBlocked(peerID: peerID) {
            if peerID.isGeoDM || peerID.isGeoChat,
               let hex = chatViewModel.fullNostrHex(forSenderPeerID: peerID) {
                chatViewModel.unblockGeohashUser(pubkeyHexLowercased: hex, displayName: displayName, target: target)
            } else {
                chatViewModel.unblockMeshPeer(peerID: peerID, displayName: displayName)
            }
        } else {
            if peerID.isGeoDM || peerID.isGeoChat,
               let hex = chatViewModel.fullNostrHex(forSenderPeerID: peerID) {
                chatViewModel.blockGeohashUser(pubkeyHexLowercased: hex, displayName: displayName, target: target)
            } else {
                chatViewModel.blockMeshPeer(peerID: peerID, displayName: displayName)
            }
        }
        refreshSelectedConversation()
        settingsRevision &+= 1
    }

    func clearHistory(for peerID: PeerID) {
        conversations.clear(.directPeer(peerID))
        chatViewModel.flushPersistedPrivateHistorySynchronously()
        settingsRevision &+= 1
    }

    private func bind() {
        observeSelectedPrivatePeer()

        ObservationToken.observe { [weak self] in
            guard let self else { return }
            _ = self.chatViewModel.allPeers
            _ = self.chatViewModel.allPeersRevision
        } onChange: { [weak self] in
            self?.refreshSelectedConversation()
        }
        .store(in: &observations)

        observePeerIdentityStore()

        NotificationCenter.default.publisher(for: .favoriteStatusChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshSelectedConversation()
            }
            .store(in: &cancellables)

        ObservationToken.observe { [weak self] in
            guard let self else { return }
            _ = self.chatViewModel.groupStore.groups
            _ = self.chatViewModel.groupStore.locallyParticipatedGroupIDs
            _ = self.chatViewModel.groupStore.verifiedMemberBindingsByGroupID
        } onChange: { [weak self] in
            guard let self else { return }
            self.groupRevision &+= 1
            self.refreshSelectedConversation()
        }
        .store(in: &observations)

        ObservationToken.observe { [weak self] in
            _ = self?.chatViewModel.nostrPeerRouteStore.routes
        } onChange: { [weak self] in
            self?.refreshSelectedConversation()
        }
        .store(in: &observations)

        NotificationCenter.default.publisher(for: .peerStatusUpdated)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshSelectedConversation()
            }
            .store(in: &cancellables)

        ObservationToken.observe { [weak self] in
            _ = self?.locationChannelsModel.selectedChannel
        } onChange: { [weak self] in
            self?.refreshSelectedConversation()
        }
        .store(in: &observations)

        ObservationToken.observe({ [weak self] in
            self?.nostrRelayManager.isDMRelayConnected
        }) { [weak self] _ in
            self?.refreshSelectedConversation()
        }
        .store(in: &observations)

        ObservationToken.observe({ [weak self] in
            self?.networkActivationService.activationAllowed
        }) { [weak self] _ in
            self?.refreshSelectedConversation()
        }
        .store(in: &observations)

        Self.subscribeDeviceLinkingChanges(
            center: notificationCenter,
            linkingService: linkingService,
            model: self
        )
        .store(in: &cancellables)

        notificationCenter.publisher(for: PrivacyModeSettings.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.settingsRevision &+= 1
            }
            .store(in: &cancellables)

        ObservationToken.observe { [weak self] in
            guard let self else { return }
            _ = self.chatViewModel.encryptedHistoryStore.timers
            _ = self.chatViewModel.encryptedHistoryStore.isLoadUnavailable
            _ = self.chatViewModel.encryptedHistoryStore.isLoadInFlight
            _ = self.chatViewModel.encryptedHistoryStore.hasPendingTimerLoad
            _ = self.chatViewModel.groupStore.groups
            _ = self.chatViewModel.groupStore.locallyParticipatedGroupIDs
            _ = self.chatViewModel.groupStore.verifiedMemberBindingsByGroupID
            _ = self.chatViewModel.groupStore.hasCompleteRosterState
            _ = self.chatViewModel.nostrPeerRouteStore.routes
            _ = self.chatViewModel.nostrPeerRouteStore.hasCompleteRouteState
        } onChange: { [weak self] in
            self?.settingsRevision &+= 1
        }
        .store(in: &observations)
    }

    private nonisolated static func subscribeDeviceLinkingChanges(
        center: NotificationCenter,
        linkingService: DeviceLinkingService,
        model: PrivateConversationModel
    ) -> AnyCancellable {
        center
            .publisher(for: DeviceLinkingService.didChangeNotification, object: linkingService)
            .sink { [weak model] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        _ = model?.refreshMultiDeviceSelfCopySync()
                    }
                } else {
                    Task { @MainActor [weak model] in
                        _ = model?.refreshMultiDeviceSelfCopySync()
                    }
                }
            }
    }

    private func observePeerIdentityStore() {
        ObservationToken.observe { [weak self] in
            guard let self else { return }
            _ = self.peerIdentityStore.encryptionStatuses
            _ = self.peerIdentityStore.verifiedFingerprintsRevision
        } onChange: { [weak self] in
            self?.refreshSelectedConversation()
        }
        .store(in: &observations)
    }

    private func observeSelectedPrivatePeer() {
        ObservationToken.observe { [weak self] in
            _ = self?.conversations.selectedPrivatePeerID
        } onChange: { [weak self] in
            self?.refreshSelectedConversation()
        }
        .store(in: &observations)
    }

    private func refreshSelectedConversation() {
        contactStatusRevision &+= 1
        let nextPeerID = conversations.selectedPrivatePeerID
        let nextHeaderState = nextPeerID.flatMap { peerID in
            makeHeaderState(for: peerID)
        }
        if selectedHeaderState != nextHeaderState {
            selectedHeaderState = nextHeaderState
        }
    }

    private func makeHeaderState(for conversationPeerID: PeerID) -> PrivateConversationHeaderState {
        // Group chats: the "peer" is the whole crew. Name + member count in
        // the header; availability reads as mesh since group traffic floods
        // the local mesh, and the per-peer encryption badge does not apply.
        if conversationPeerID.isGroup {
            let displayName: String
            var meshCount = 0
            var nostrCount = 0
            var nostrQueuedCount = 0
            var otherCount = 0
            let nostrRelaysUp = chatViewModel.isNostrDMRelayConnected()
            if let group = chatViewModel.groupStore.group(for: conversationPeerID) {
                displayName = "#\(group.name) (\(group.members.count))"
                let myFP = chatViewModel.myNoiseFingerprint()
                for member in group.members where member.fingerprint != myFP {
                    otherCount += 1
                    let onMesh = chatViewModel.connectedPeerID(forFingerprint: member.fingerprint) != nil
                    let hasNostrRoute = chatViewModel.resolvedNostrPubkeyHex(for: member) != nil
                    if onMesh {
                        meshCount += 1
                    } else if hasNostrRoute {
                        if nostrRelaysUp {
                            nostrCount += 1
                        } else {
                            nostrQueuedCount += 1
                        }
                    }
                }
            } else {
                displayName = String(localized: "common.unknown", comment: "Fallback label for unknown peer")
            }
            let groupAvailability: PrivateConversationAvailability = {
                if meshCount > 0 { return .bluetoothConnected }
                if nostrCount > 0 { return .nostrAvailable }
                if nostrQueuedCount > 0 { return .nostrQueued }
                return .offline
            }()
            return PrivateConversationHeaderState(
                conversationPeerID: conversationPeerID,
                headerPeerID: conversationPeerID,
                displayName: displayName,
                availability: groupAvailability,
                encryptionStatus: nil,
                groupMeshReachableCount: meshCount,
                groupNostrReachableCount: nostrCount,
                groupNostrQueuedCount: nostrQueuedCount,
                groupOtherMemberCount: otherCount
            )
        }

        let headerPeerID = chatViewModel.getShortIDForNoiseKey(conversationPeerID)
        let peer = chatViewModel.getPeer(byID: headerPeerID)
        let displayName = resolveDisplayName(for: conversationPeerID, headerPeerID: headerPeerID, peer: peer)
        // Geo DMs are always routed through BitChat private envelopes over
        // Nostr; reflect live relay state honestly so offline GeoDMs read as
        // queued rather than live.
        let availability: PrivateConversationAvailability = conversationPeerID.isGeoDM
            ? (chatViewModel.isNostrDMRelayConnected() ? .nostrAvailable : .nostrQueued)
            : resolveAvailability(for: headerPeerID, peer: peer)
        let encryptionStatus: EncryptionStatus? = conversationPeerID.isGeoDM
            ? nil
            : chatViewModel.getEncryptionStatus(for: headerPeerID)
        let isVerified: Bool = {
            guard !conversationPeerID.isGeoDM else { return false }
            let fingerprint = chatViewModel.getFingerprint(for: headerPeerID)
                ?? chatViewModel.getFingerprint(for: conversationPeerID)
                ?? conversationPeerID.noiseKey?.sha256Fingerprint()
            return fingerprint.map { peerIdentityStore.isVerified($0) } ?? false
        }()

        return PrivateConversationHeaderState(
            conversationPeerID: conversationPeerID,
            headerPeerID: headerPeerID,
            displayName: displayName,
            availability: availability,
            encryptionStatus: encryptionStatus,
            isVerified: isVerified
        )
    }

    private func resolveDisplayName(
        for conversationPeerID: PeerID,
        headerPeerID: PeerID,
        peer: BitchatPeer?
    ) -> String {
        if conversationPeerID.isGeoDM, case .location(let channel) = locationChannelsModel.selectedChannel {
            return "#\(channel.geohash)/@\(chatViewModel.geohashDisplayName(for: conversationPeerID))"
        }
        // Local alias wins over a live peer row's announced nickname.
        if let fingerprint = chatViewModel.getFingerprint(for: headerPeerID),
           let social = chatViewModel.identityManager.getSocialIdentity(for: fingerprint),
           let pet = social.localPetname, !pet.isEmpty {
            return pet
        }
        if headerPeerID.id.count == 16 {
            let candidates = chatViewModel.identityManager.getCryptoIdentitiesByPeerIDPrefix(headerPeerID)
            if let identity = candidates.first,
               let social = chatViewModel.identityManager.getSocialIdentity(for: identity.fingerprint),
               let pet = social.localPetname, !pet.isEmpty {
                return pet
            }
        } else if let noiseKey = headerPeerID.noiseKey {
            let fingerprint = noiseKey.sha256Fingerprint()
            if let social = chatViewModel.identityManager.getSocialIdentity(for: fingerprint),
               let pet = social.localPetname, !pet.isEmpty {
                return pet
            }
        }
        if let displayName = peer?.displayName {
            return displayName
        }
        if let nickname = chatViewModel.meshService.peerNickname(peerID: headerPeerID) {
            return nickname
        }
        if let favorite = favoriteStatus(for: headerPeerID), !favorite.peerNickname.isEmpty {
            return favorite.peerNickname
        }
        if headerPeerID.id.count == 16 {
            let candidates = chatViewModel.identityManager.getCryptoIdentitiesByPeerIDPrefix(headerPeerID)
            if let identity = candidates.first,
               let social = chatViewModel.identityManager.getSocialIdentity(for: identity.fingerprint),
               !social.claimedNickname.isEmpty {
                return social.claimedNickname
            }
        } else if let noiseKey = headerPeerID.noiseKey {
            let fingerprint = noiseKey.sha256Fingerprint()
            if let social = chatViewModel.identityManager.getSocialIdentity(for: fingerprint),
               !social.claimedNickname.isEmpty {
                return social.claimedNickname
            }
        }

        if conversationPeerID.isGeoDM {
            let nostrName = chatViewModel.geohashDisplayName(for: conversationPeerID)
            if !nostrName.isEmpty {
                return nostrName
            }
        }

        return String(localized: "common.unknown", comment: "Fallback label for unknown peer")
    }

    private func resolveAvailability(for headerPeerID: PeerID, peer: BitchatPeer?) -> PrivateConversationAvailability {
        let nostrRelaysUp = chatViewModel.isNostrDMRelayConnected()
        if let connectionState = peer?.connectionState {
            switch connectionState {
            case .bluetoothConnected:
                return .bluetoothConnected
            case .meshReachable:
                return .meshReachable
            case .nostrAvailable:
                return nostrRelaysUp ? .nostrAvailable : .nostrQueued
            case .offline:
                break
            }
        }

        if chatViewModel.meshService.isPeerConnected(headerPeerID) || chatViewModel.connectedPeers.contains(headerPeerID) {
            return .bluetoothConnected
        }
        if chatViewModel.meshService.isPeerReachable(headerPeerID) {
            return .meshReachable
        }
        let favorite = favoriteStatus(for: headerPeerID)
        let hasFavoriteNostr = (favorite?.isMutual == true && favorite?.hasValidNostrPublicKey == true)
        if hasFavoriteNostr || chatViewModel.hasDirectNostrRoute(for: headerPeerID) {
            return nostrRelaysUp ? .nostrAvailable : .nostrQueued
        }

        return .offline
    }
}
