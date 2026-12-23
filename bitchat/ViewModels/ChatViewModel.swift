//
// ChatViewModel.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

///
/// # ChatViewModel
///
/// The central business logic and state management component for BitChat.
/// Coordinates between the UI layer and the networking/encryption services.
///
/// ## Overview
/// ChatViewModel implements the MVVM pattern, serving as the binding layer between
/// SwiftUI views and the underlying BitChat services. It manages:
/// - Message state and delivery
/// - Peer connections and presence
/// - Private chat sessions
/// - Command processing
/// - UI state like autocomplete and notifications
///
/// ## Architecture
/// The ViewModel acts as:
/// - **Transport Event Delegate**: Receives typed transport events from BLEService
/// - **State Manager**: Maintains all UI-relevant state with `@Observable` properties
/// - **Command Processor**: Handles IRC-style commands (/msg, /who, etc.)
/// - **Message Router**: Directs messages to appropriate chats (public/private)
///
/// ## Key Features
///
/// ### Message Management
/// - Efficient message handling with duplicate detection
/// - Maintains separate public and private message queues
/// - Limits message history to prevent memory issues (1337 messages)
/// - Tracks delivery and read receipts
///
/// ### Privacy Features
/// - Ephemeral by design - no persistent message storage
/// - Supports verified fingerprints for secure communication
/// - Blocks messages from blocked users
/// - Emergency wipe capability (triple-tap)
///
/// ### User Experience
/// - Smart autocomplete for mentions and commands
/// - Unread message indicators
/// - Connection status tracking
/// - Favorite peers management
///
/// ## Command System
/// Supports IRC-style commands:
/// - `/nick <name>`: Change nickname
/// - `/msg <user> <message>`: Send private message
/// - `/who`: List connected peers
/// - `/slap <user>`: Fun interaction
/// - `/clear`: Clear message history
/// - `/help`: Show available commands
///
/// ## Performance Optimizations
/// - SwiftUI automatically optimizes UI updates
/// - Caches expensive computations (encryption status)
/// - Debounces autocomplete suggestions
/// - Efficient peer list management
///
/// ## Thread Safety
/// - All `@Observable` state updates happen on the main actor
/// - Background operations use proper queue management
/// - Atomic operations for critical state updates
///
/// ## Usage Example
/// ```swift
/// let viewModel = ChatViewModel()
/// viewModel.nickname = "Alice"
/// viewModel.startServices()
/// viewModel.sendMessage("Hello, mesh network!")
/// ```
///

import BitLogger
import BitFoundation
import Foundation
import Observation
import SwiftUI
import Combine
import CommonCrypto
import CoreBluetooth
#if os(iOS)
import UIKit
#endif
import UniformTypeIdentifiers

struct PanicNetworkLifecycle: Sendable {
    let stop: @MainActor @Sendable () -> Void
    let restart: @MainActor @Sendable () -> Void

    static let noop = PanicNetworkLifecycle(stop: {}, restart: {})

    static var live: PanicNetworkLifecycle {
        PanicNetworkLifecycle(
            stop: {
                GeohashPresenceService.shared.stopForPanic()
                NetworkActivationService.shared.stopForPanic()
            },
            restart: {
                NetworkActivationService.shared.start()
                GeohashPresenceService.shared.start()
            }
        )
    }
}

/// Panic-wipe steps that keep pre-wipe alerts off the Lock Screen.
///
/// `fenceExtension` must run before `clear`. The Notification Service
/// Extension is a separate process: until its shared key is gone and its
/// generation has advanced, it can still post a decrypted banner after
/// Notification Center was emptied.
struct PanicNotificationOperations: Sendable {
    let fenceExtension: @MainActor @Sendable () -> Void
    let clear: @MainActor @Sendable () -> Void

    static var live: PanicNotificationOperations {
        PanicNotificationOperations(
            fenceExtension: { PushNotificationExtensionBridge.clearAll() },
            clear: { NotificationService.shared.clearAllNotificationsForPanic() }
        )
    }
}

/// Manages the application state and business logic for BitChat.
/// Acts as the primary coordinator between UI components and backend services,
/// implementing `SynchronousMessageTransportEventDelegate` to handle network events.
@Observable
@MainActor
final class ChatViewModel: SynchronousMessageTransportEventDelegate, CommandContextProvider, GeohashParticipantContext, NostrInboundPipelineContext {
    // Use MessageFormattingEngine.Patterns for regex matching (shared, precompiled)
    typealias Patterns = MessageFormattingEngine.Patterns

    typealias GeoOutgoingContext = (channel: GeohashChannel, event: NostrEvent, identity: NostrIdentity, teleported: Bool)

    @MainActor
    var canSendMediaInCurrentContext: Bool {
        if let peer = selectedPrivateChatPeer {
            if peer.isGeoDM || peer.isGeoChat {
                return false
            }
            if peer.isGroup {
                return isActiveGroup(peer)
            }
            // Photos and voice notes work in 1:1 DMs (BLE Noise when nearby,
            // encrypted Blossom over Nostr when remote) and encrypted groups.
            return true
        }
        switch activeChannel {
        case .mesh: return true
        case .location: return false
        }
    }

    @ObservationIgnored var publicRateLimiter = MessageRateLimiter(
        senderCapacity: TransportConfig.uiSenderRateBucketCapacity,
        senderRefillPerSec: TransportConfig.uiSenderRateBucketRefillPerSec,
        contentCapacity: TransportConfig.uiContentRateBucketCapacity,
        contentRefillPerSec: TransportConfig.uiContentRateBucketRefillPerSec
    )

    /// Hides public spam on the mesh and geohash timelines. Under test each
    /// view model gets its own, so parallel tests don't share sender history.
    @ObservationIgnored let spamFilter: SpamFilter = TestEnvironment.isRunningTests ? SpamFilter() : .shared

    // MARK: - Observable Properties

    /// Read-only derived view of the ACTIVE public channel's conversation in
    /// the single-writer `ConversationStore`. SwiftUI renders through
    /// `PublicChatModel` (which observes the `Conversation` object directly);
    /// this view serves the coordinators/commands that need "the visible
    /// timeline" plus tests. Hot enough that the array is cached and
    /// invalidated from the store's `changes` subject (filtered to the
    /// active conversation) and on channel switches.
    @MainActor
    var messages: [BitchatMessage] {
        if let cached = visibleMessagesCache { return cached }
        // Read-only lookup (never creates the conversation): this getter
        // runs during SwiftUI renders, where mutating the store's
        // observed collections would invalidate mid-view-update.
        let current = conversations.conversationsByID[ConversationID(channelID: activeChannel)]?.messages ?? []
        visibleMessagesCache = current
        return current
    }
    @ObservationIgnored var visibleMessagesCache: [BitchatMessage]?
    @ObservationIgnored var currentColorScheme: ColorScheme = .light
    @ObservationIgnored var currentTheme: AppTheme = .matrix
    private(set) var panicRecoveryBlocked = false
    var networkActivationAllowed: Bool { !panicRecoveryBlocked }
    private var canonicalNicknameStorage: String = ""
    /// Monotonic counter bumped whenever `canonicalNicknameStorage` changes its
    /// UTF-8 byte sequence, so downstream mirrors still observe NFC/NFD updates
    /// that compare equal under `String.==`.
    private(set) var nicknameRevision: UInt64 = 0
    var nickname: String {
        get { canonicalNicknameStorage }
        set {
            // Canonicalize before publishing: trim whitespace (whitespace-only
            // becomes ""), apply Unicode NFC so accented names match regardless
            // of how they were typed, and cap to AnnouncementPacket's 255-byte
            // UTF-8 TLV limit. Normalizing before writing tracked storage
            // ensures observers never receive raw un-normalized NFD or overlong values.
            let cleaned = (newValue.trimmedOrNilIfEmpty ?? "")
                .normalizedNickname
                .truncatedToUTF8Bytes(String.maxNicknameUTF8Bytes)
                .trimmedOrNilIfEmpty ?? ""
            if !cleaned.utf8.elementsEqual(canonicalNicknameStorage.utf8) {
                canonicalNicknameStorage = cleaned
                nicknameRevision &+= 1
            }
            // Update mesh service nickname if it's initialized
            if !isPanicResetting, !meshService.myPeerID.isEmpty {
                meshService.setNickname(canonicalNicknameStorage)
            }
        }
    }

    // MARK: - Service Delegates

    @ObservationIgnored let commandProcessor: CommandProcessor
    @ObservationIgnored let messageRouter: MessageRouter
    @ObservationIgnored let privateChatManager: PrivateChatManager
    @ObservationIgnored let unifiedPeerService: UnifiedPeerService
    @ObservationIgnored let autocompleteService: AutocompleteService
    @ObservationIgnored let deduplicationService: MessageDeduplicationService  // internal for test access
    @ObservationIgnored lazy var outgoingCoordinator = ChatOutgoingCoordinator(context: self)
    @ObservationIgnored lazy var lifecycleCoordinator = ChatLifecycleCoordinator(context: self)
    @ObservationIgnored lazy var transportEventCoordinator = ChatTransportEventCoordinator(context: self)
    @ObservationIgnored lazy var peerListCoordinator = ChatPeerListCoordinator(context: self)
    @ObservationIgnored lazy var messageFormatter = ChatMessageFormatter(viewModel: self)
    @ObservationIgnored lazy var peerIdentityCoordinator = ChatPeerIdentityCoordinator(context: self)
    @ObservationIgnored lazy var deliveryCoordinator = ChatDeliveryCoordinator(context: self)
    @ObservationIgnored lazy var composerCoordinator = ChatComposerCoordinator(context: self)
    @ObservationIgnored lazy var publicConversationCoordinator = ChatPublicConversationCoordinator(context: self)
    @ObservationIgnored lazy var privateConversationCoordinator = ChatPrivateConversationCoordinator(context: self)
    @ObservationIgnored lazy var nostrCoordinator = ChatNostrCoordinator(context: self, peerInteropStore: .shared)
    @ObservationIgnored lazy var mediaTransferCoordinator = ChatMediaTransferCoordinator(context: self)
    @ObservationIgnored lazy var liveVoiceCoordinator = ChatLiveVoiceCoordinator(
        context: self,
        sweepsOnInit: !TestEnvironment.isRunningTests,
        asyncStartupSweep: true
    )
    @ObservationIgnored lazy var verificationCoordinator = ChatVerificationCoordinator(context: self)
    @ObservationIgnored lazy var groupCoordinator = ChatGroupCoordinator(context: self)
    @ObservationIgnored lazy var vouchCoordinator = ChatVouchCoordinator(context: self)

    // Computed properties for compatibility
    @MainActor
    var connectedPeers: Set<PeerID> { unifiedPeerService.connectedPeerIDs }
    /// Monotonic counter incremented only when `allPeers`'s peer-ID membership
    /// changes, allowing `ChatMessageFormatter` to skip O(N) mesh palette
    /// seed rebuilds on every row lookup.
    @ObservationIgnored private(set) var meshPeerMembershipRevision: UInt64 = 0
    /// Monotonic counter incremented when either peer-ID membership OR any
    /// peer's display nickname changes, so sender-name lookup indexes stay fresh.
    @ObservationIgnored private(set) var meshPeerDisplayNameRevision: UInt64 = 0
    /// Monotonic counter incremented on every `allPeers` write so observers
    /// still refresh when peer metadata (nickname, connectivity, favorite,
    /// petname) changes while `BitchatPeer.==` (peerID-only) compares equal.
    private(set) var allPeersRevision: UInt64 = 0
    var allPeers: [BitchatPeer] = [] {
        didSet {
            allPeersRevision &+= 1
            let membershipChanged = oldValue.count != allPeers.count
                || zip(oldValue, allPeers).contains(where: { $0.peerID != $1.peerID })
            if membershipChanged {
                meshPeerMembershipRevision &+= 1
                meshPeerDisplayNameRevision &+= 1
            } else if zip(oldValue, allPeers).contains(where: { $0.nickname != $1.nickname }) {
                meshPeerDisplayNameRevision &+= 1
            }
        }
    }
    /// Nickname of whoever is talking live in the public mesh channel right
    /// now (floor-courtesy indicator on the composer mic), nil when nobody.
    var activePublicVoiceTalker: String?
    /// Peer currently talking live in a direct message, nil when nobody.
    var activeDirectVoiceTalker: LiveVoiceTalker?

    /// Read-only derived view of all direct conversations in the
    /// `ConversationStore`, keyed by routing peer ID. Serves the coordinator
    /// reads that genuinely need the whole dictionary (migration scans,
    /// unread resolution); simple per-peer reads go through
    /// `privateMessages(for:)` instead. All mutations go through the
    /// private-chat intent ops below. Rebuilt per access —
    /// O(#conversations) thanks to COW message arrays; measured equal to a
    /// change-invalidated cache on `pipeline.privateIngest`, so the simpler
    /// form wins.
    @MainActor
    var privateChats: [PeerID: [BitchatMessage]] {
        conversations.directMessagesByRoutingPeerID()
    }
    @MainActor
    var selectedPrivateChatPeer: PeerID? {
        get { privateChatManager.selectedPeer }
        set {
            if let peerID = newValue {
                privateChatManager.startChat(with: peerID)
            } else {
                privateChatManager.endChat()
            }
        }
    }
    /// Read-only derived view of the store's unread direct conversations.
    /// Mutate via `markPrivateChatUnread(_:)` / `markPrivateChatRead(_:)`.
    @MainActor
    var unreadPrivateMessages: Set<PeerID> {
        conversations.unreadDirectRoutingPeerIDs()
    }

    /// Open the most relevant private chat when tapping the toolbar unread icon.
    /// Prefers the most recently active unread conversation, otherwise the most recent PM.
    @MainActor
    func openMostRelevantPrivateChat() {
        peerIdentityCoordinator.openMostRelevantPrivateChat()
    }

    //
    var peerIDToPublicKeyFingerprint: [PeerID: String] {
        get { peerIdentityStore.peerFingerprintsByPeerID }
        set { peerIdentityStore.replaceFingerprintMappings(newValue) }
    }
    var selectedPrivateChatFingerprint: String? {
        get { peerIdentityStore.selectedPrivateChatFingerprint }
        set { peerIdentityStore.setSelectedPrivateChatFingerprint(newValue) }
    }

    // Resolve short mesh ID (16-hex) from a full Noise public key hex (64-hex)
    @MainActor
    func getShortIDForNoiseKey(_ fullNoiseKeyHex: PeerID) -> PeerID {
        guard fullNoiseKeyHex.id.count == 64 else { return fullNoiseKeyHex }
        // Check known peers for a noise key match
        if let match = allPeers.first(where: { PeerID(hexData: $0.noisePublicKey) == fullNoiseKeyHex }) {
            return match.peerID
        }
        // Also search cache mapping
        if let shortPeerID = peerIdentityStore.shortPeerID(forStablePeerID: fullNoiseKeyHex) {
            return shortPeerID
        }
        return fullNoiseKeyHex
    }

    @MainActor
    func cacheStablePeerID(_ stablePeerID: PeerID, for shortPeerID: PeerID) {
        peerIdentityStore.setStablePeerID(stablePeerID, forShortID: shortPeerID)
    }

    @MainActor
    func cachedStablePeerID(for shortPeerID: PeerID) -> PeerID? {
        peerIdentityStore.stablePeerID(forShortID: shortPeerID)
    }

    var hasTrackedPrivateChatSelection: Bool {
        selectedPrivateChatFingerprint != nil
    }

    @ObservationIgnored @MainActor
    private var voiceCapturePanicHandlers: [UUID: @MainActor () -> Void] = [:]

    @MainActor
    func setVoiceCapturePanicHandler(_ handler: (@MainActor () -> Void)?, id: UUID) {
        if let handler {
            voiceCapturePanicHandlers[id] = handler
        } else {
            voiceCapturePanicHandlers.removeValue(forKey: id)
        }
    }

    @MainActor
    func abortActiveVoiceCaptures() {
        for handler in Array(voiceCapturePanicHandlers.values) {
            handler()
        }
    }

    @ObservationIgnored var peerIndex: [PeerID: BitchatPeer] = [:]

    // MARK: - Autocomplete Properties

    var autocompleteSuggestions: [String] = []
    var showAutocomplete: Bool = false
    @ObservationIgnored var autocompleteRange: NSRange? = nil
    var selectedAutocompleteIndex: Int = 0

    // MARK: - Services and Storage

    @ObservationIgnored let meshService: Transport
    @ObservationIgnored let idBridge: NostrIdentityBridge
    @ObservationIgnored let identityManager: SecureIdentityStateManagerProtocol
    /// Single source of truth for conversation message state and selection
    /// (docs/CONVERSATION-STORE-DESIGN.md). Owned by `AppRuntime` and passed
    /// through.
    @ObservationIgnored let conversations: ConversationStore
    @ObservationIgnored let peerIdentityStore: PeerIdentityStore
    @ObservationIgnored let locationPresenceStore: LocationPresenceStore
    @ObservationIgnored let locationManager: LocationChannelManager

    @ObservationIgnored var nostrRelayManager: NostrRelayManager?
    @ObservationIgnored var geohashNostrTransportStorage: NostrTransport?
    @ObservationIgnored let userDefaults: UserDefaults
    @ObservationIgnored let keychain: KeychainManagerProtocol
    @ObservationIgnored let panicRecoveryOperations: PanicRecoveryOperations
    @ObservationIgnored let panicNetworkLifecycle: PanicNetworkLifecycle
    @ObservationIgnored let panicNotificationOperations: PanicNotificationOperations
    @ObservationIgnored let isNostrActivationAllowed: @MainActor () -> Bool
    @ObservationIgnored var isPanicResetting = false
    /// Per-window hooks that synchronously cancel active outgoing voice capture
    /// before local media wipes (`clearPersistedPrivateHistory` and ephemeral
    /// `applicationWillTerminate`), keyed by window ID so closing one window
    /// never clears another window's hook.
    @ObservationIgnored var localMediaWipePreparations: [UUID: @MainActor () -> Void] = [:]
    /// Private group membership: keys in the keychain, metadata on disk.
    @ObservationIgnored let groupStore: GroupStore
    @ObservationIgnored let groupOutboxStore: GroupOutboxStore?
    @ObservationIgnored let nostrPeerRouteStore: NostrPeerRouteStore
    /// Encrypted local persistence for private DMs and group chats, plus
    /// per-chat disappearing message timers.
    @ObservationIgnored let encryptedHistoryStore: EncryptedHistoryStore
    @ObservationIgnored let notificationService: NotificationService
    @ObservationIgnored var historyPersistTask: Task<Void, Never>?
    @ObservationIgnored var expirationSweepTask: Task<Void, Never>?
    @ObservationIgnored let nicknameKey = "bitchat.nickname"
    // Location channel state (macOS supports manual geohash selection)
    var activeChannel: ChannelID {
        get { conversations.activeChannel }
        set {
            guard conversations.activeChannel != newValue else { return }
            conversations.setActiveChannel(newValue)
            visibleMessagesCache = nil
        }
    }
    // Single-writer: mutate only via `setGeoChatSubscriptionID(_:)` / `setGeoDmSubscriptionID(_:)` below.
    @ObservationIgnored private(set) var geoSubscriptionID: String? = nil
    @ObservationIgnored private(set) var geoDmSubscriptionID: String? = nil
    var currentGeohash: String? {
        get { locationPresenceStore.currentGeohash }
        set { locationPresenceStore.setCurrentGeohash(newValue) }
    }
    @ObservationIgnored var cachedGeohashIdentity: (geohash: String, identity: NostrIdentity)? = nil // Cache current geohash identity
    @ObservationIgnored var lastObservedDeviceSeedState: NostrIdentityBridge.PersistedDeviceSeedState = .absent

    func invalidateCachedGeohashIdentity() {
        cachedGeohashIdentity = nil
        reconcileGeohashStateWithPersistedDeviceSeed()
    }

    private func reconcileGeohashStateWithPersistedDeviceSeed() {
        let currentSeedState = idBridge.persistedDeviceSeedState()
        guard currentSeedState != .unavailable else { return }

        let effectivePreviousState: NostrIdentityBridge.PersistedDeviceSeedState
        if case .present = lastObservedDeviceSeedState {
            effectivePreviousState = lastObservedDeviceSeedState
        } else if let materialized = idBridge.lastMaterializedDeviceSeedFingerprintSnapshot() {
            effectivePreviousState = .present(materialized)
        } else {
            effectivePreviousState = lastObservedDeviceSeedState
        }

        let didRotateOrClearExistingSeed: Bool
        switch (effectivePreviousState, currentSeedState) {
        case (.present(let previousFingerprint), .present(let currentFingerprint)):
            didRotateOrClearExistingSeed = previousFingerprint != currentFingerprint
        case (.present, .absent):
            didRotateOrClearExistingSeed = true
        default:
            didRotateOrClearExistingSeed = false
        }

        lastObservedDeviceSeedState = currentSeedState
        if case .present(let currentFingerprint) = currentSeedState {
            idBridge.recordMaterializedDeviceSeedFingerprint(currentFingerprint)
        } else {
            idBridge.recordMaterializedDeviceSeedFingerprint(nil)
        }

        guard didRotateOrClearExistingSeed else { return }
        let preservedAccountHex = idBridge.currentPersistedNostrPublicKeyHex()
        NostrTransport.sharedAckPacer.resetGeohashAcks(preservingAccountPubkeyHex: preservedAccountHex)
        geohashNostrTransportStorage?.resetGeohashAcks(preservingAccountPubkeyHex: preservedAccountHex)
        privateConversationCoordinator.resetGeohashStateForSeedChange(preservingAccountPubkeyHex: preservedAccountHex)
        clearDerivedGeoDeliveryAcks(preservingAccountPubkeyHex: preservedAccountHex)
    }
    var geoNicknames: [String: String] {
        get { locationPresenceStore.geoNicknames }
        set { locationPresenceStore.replaceGeoNicknames(newValue) }
    } // pubkeyHex(lowercased) -> nickname
    // Live "tor is blocked" state for the connectivity banner. Stays up until
    // Tor starts a fresh attempt or gets through.
    var torBlocked: Bool = false
    // Debounced transient Tor starting/restarting state surfaced as a subtle,
    // self-dismissing banner on internet-dependent views (never written into
    // chat history).
    var torTransientStatus: TorTransientStatus? = nil
    // Un-debounced Tor activity so `.TorWillStart` emitted mid-restart does
    // not downgrade `.restarting` to `.starting` or stretch the debounce.
    @ObservationIgnored var torPendingActivity: TorTransientStatus? = nil
    @ObservationIgnored var torTransientBannerDebounce: TimeInterval = TransportConfig.uiTorTransientBannerDebounceSeconds
    @ObservationIgnored var torTransientDebounceTask: Task<Void, Never>? = nil
    @ObservationIgnored var torTransientGeneration: UInt64 = 0
    @ObservationIgnored var geoChannelCoordinator: GeoChannelCoordinator?

    // MARK: - Caches

    // MARK: - Social Features (Delegated to PeerStateManager)

    @MainActor
    var blockedUsers: Set<String> { unifiedPeerService.blockedUsers }

    // MARK: - Encryption and Security

    var verifiedFingerprints: Set<String> {
        get { peerIdentityStore.verifiedFingerprints }
        set { peerIdentityStore.setVerifiedFingerprints(newValue) }
    }  // Set of verified fingerprints

    // Bluetooth state management
    /// Monotonic counter bumped on every `showBluetoothAlert` write so
    /// consecutive alertable radio states (e.g. `.poweredOff` -> `.unauthorized`)
    /// re-present even after `AppChromeModel` dismisses the alert locally.
    private(set) var bluetoothAlertRevision: UInt64 = 0
    var showBluetoothAlert = false {
        didSet { bluetoothAlertRevision &+= 1 }
    }
    var bluetoothAlertMessage = ""
    var bluetoothState: CBManagerState = .unknown
    var legacyPrivateMediaConsentRequest: LegacyPrivateMediaConsentRequest?
    @ObservationIgnored @MainActor var queuedPrivateChatClears: [
        PendingPrivateChatClear
    ] = []
    @ObservationIgnored @MainActor var privateChatClearInFlight = false
    @ObservationIgnored @MainActor var privateChatClearGeneration: UInt64 = 0
    @ObservationIgnored @MainActor var cachedMyFriendInvite: (
        nickname: String,
        noisePublicKey: Data,
        signingPublicKey: Data,
        nostrPubkeyHex: String,
        invite: FriendInvite
    )?
    @ObservationIgnored var pendingLegacyPrivateMediaConsents: [PendingLegacyPrivateMediaConsent] = []

    func performDeliveryUpdate(_ update: @escaping @MainActor (ChatDeliveryCoordinator) -> Void) {
        update(deliveryCoordinator)
    }
    // Geohash participant tracker
    @ObservationIgnored let participantTracker = GeohashParticipantTracker(activityCutoff: -TransportConfig.uiRecentCutoffFiveMinutesSeconds)
    // Participants who indicated they teleported (by tag in their events)
    var teleportedGeo: Set<String> {
        get { locationPresenceStore.teleportedGeo }
        set { locationPresenceStore.replaceTeleportedGeo(newValue) }
    }  // lowercased pubkey hex
    // Sampling subscriptions for multiple geohashes (when channel sheet is open)
    // Single-writer: mutate only via `addGeoSamplingSub` / `removeGeoSamplingSub` / `clearGeoSamplingSubs` below.
    @ObservationIgnored private(set) var geoSamplingSubs: [String: String] = [:] // subID -> geohash
    @ObservationIgnored var lastGeoNotificationAt: [String: Date] = [:] // geohash -> last notify time

    // MARK: - Message Delivery Tracking

    @ObservationIgnored var cancellables = Set<AnyCancellable>()
    @ObservationIgnored var observations = Set<ObservationToken>()

    var transferIdToMessageIDs: [String: [String]] {
        mediaTransferCoordinator.transferIdToMessageIDs
    }

    var messageIDToTransferId: [String: String] {
        mediaTransferCoordinator.messageIDToTransferId
    }

    // MARK: - Public message batching (UI perf)
    @ObservationIgnored let publicMessagePipeline: PublicMessagePipeline

    // Backing store for `sentReadReceipts` persistence. `.standard` in
    // production; injectable so tests can use a scratch suite that does not
    // leak state between runs.
    @ObservationIgnored let readReceiptsDefaults: UserDefaults
    @ObservationIgnored private let ephemeralReadReceiptsSuiteName: String?

    /// Default read-receipt persistence store. Production uses `.standard`.
    /// Under test, every instance gets its own scratch suite: a per-process
    /// shared suite let one test's persisted receipts leak into another
    /// test's freshly constructed view model (surfaced as an order-dependent
    /// CI flake on a duplicated message ID), and tests never pollute
    /// `.standard`.
    private static func makeDefaultReadReceiptsDefaults() -> (defaults: UserDefaults, suiteName: String?) {
        guard TestEnvironment.isRunningTests else { return (.standard, nil) }
        let suiteName = "chat.bitchat.tests.readReceipts.\(UUID().uuidString)"
        guard let scratch = UserDefaults(suiteName: suiteName) else { return (.standard, nil) }
        scratch.removePersistentDomain(forName: suiteName)
        return (scratch, suiteName)
    }

    // Track sent read receipts to avoid duplicates. Persisted exclusively inside
    // `EncryptedHistoryStore` (sealed with the Keychain history key and gated on
    // `PrivacyModeSettings.persistPrivateHistory`) so Stealth / RAM-only mode and
    // ephemeral chats never write message IDs to plaintext `UserDefaults`.
    @ObservationIgnored var isRestoringPersistedHistory = false
    @ObservationIgnored var isInitialPrivateHistoryRestorePending = false
    /// Generation counter bumped whenever private history or its companion state
    /// (read receipts, timers, push-handoff ACKs) mutates, so silent background
    /// wakes with zero changes skip re-sealing the history archive.
    @ObservationIgnored private(set) var privateHistoryDirtyGeneration: UInt64 = 0
    @ObservationIgnored private(set) var lastPersistedHistoryGeneration: UInt64 = 0

    var hasUnsavedPrivateHistoryChanges: Bool {
        privateHistoryDirtyGeneration != lastPersistedHistoryGeneration
    }

    func markPrivateHistoryDirty() {
        privateHistoryDirtyGeneration &+= 1
    }

    func markPrivateHistoryPersisted() {
        lastPersistedHistoryGeneration = privateHistoryDirtyGeneration
    }

    // Holds every message ID whose read is handled: the READ was sent, or it
    // was withheld because receipts were off (see `withheldReadReceipts`).
    // Mutators explicitly call `notifyReadStateMutated()` instead of a `didSet`
    // comparing `oldValue`, avoiding O(N) CoW Set clones on every insert.
    @ObservationIgnored var sentReadReceipts: Set<String> = []  // messageID set

    // The subset of `sentReadReceipts` whose READ was withheld, never sent.
    // The retry unmarks (BLE disconnect, read-receipt queue eviction) skip
    // these IDs, so a READ the user chose not to send never goes out later.
    // Persisted next to `sentReadReceipts` in the sealed history snapshot.
    @ObservationIgnored private(set) var withheldReadReceipts: Set<String> = []

    /// Whether Stealth Mode is currently active for this app's privacy posture.
    var isStealthMode: Bool {
        PrivacyModeSettings.currentMode(in: userDefaults) == .stealth
    }

    // Handled reads in `nostr_` threads, kept per thread (see
    // `ScopedReadReceipt`). Persisted next to `sentReadReceipts` in the
    // sealed history snapshot.
    @ObservationIgnored private(set) var scopedReadReceipts: Set<ScopedReadReceipt> = []

    // The subset of `scopedReadReceipts` whose READ was withheld, never sent.
    @ObservationIgnored private(set) var scopedWithheldReadReceipts: Set<ScopedReadReceipt> = []

    // Nostr READ receipts currently queued/in-flight awaiting NIP-01 `OK`.
    // Excluded from disk snapshots while read receipts remain enabled so a
    // crash/termination before relay confirmation never permanently burns them.
    @ObservationIgnored private(set) var pendingConfirmedPlainReadReceipts: Set<String> = []
    @ObservationIgnored private(set) var pendingConfirmedScopedReadReceipts: Set<ScopedReadReceipt> = []
    /// Tracks scoped pending READ records whose handled marker migrated into a
    /// consolidated alias thread (e.g. `nostr_` → Noise-key) while still
    /// awaiting NIP-01 `OK`, so settlement reconciles both scopes.
    @ObservationIgnored private var migratedPendingReadTargets: [ScopedReadReceipt: PeerID] = [:]

    /// Authenticated DELIVERED/READ receipt that arrived before initial
    /// encrypted history restore finished (cold launch or locked-screen wake).
    struct PendingDeliveryReceipt {
        let messageID: String
        var status: DeliveryStatus
        var peerIDAliases: Set<PeerID>
        var senderPubkey: String?
        let isAccountScoped: Bool
    }
    private static let pendingDeliveryReceiptCap = 256
    @ObservationIgnored private(set) var pendingDeliveryReceipts: [PendingDeliveryReceipt] = []

    var persistedSentReadReceipts: Set<String> {
        guard sendReadReceiptsEnabled, !pendingConfirmedPlainReadReceipts.isEmpty else {
            return sentReadReceipts
        }
        return sentReadReceipts.subtracting(pendingConfirmedPlainReadReceipts.subtracting(withheldReadReceipts))
    }

    var persistedScopedReadReceipts: Set<ScopedReadReceipt> {
        guard sendReadReceiptsEnabled, !pendingConfirmedScopedReadReceipts.isEmpty else {
            return scopedReadReceipts
        }
        return scopedReadReceipts.subtracting(pendingConfirmedScopedReadReceipts.subtracting(scopedWithheldReadReceipts))
    }

    var shouldBufferUnmatchedDeliveryReceipt: Bool {
        isInitialPrivateHistoryRestorePending || encryptedHistoryStore.isLoadUnavailable
    }

    /// Whether outbound read receipts are currently enabled for this app's privacy posture.
    var sendReadReceiptsEnabled: Bool {
        PrivacyModeSettings.shouldSendReadReceipts(in: readReceiptsDefaults)
    }

    /// Scrubs any legacy plaintext `UserDefaults["sentReadReceipts"]` key and
    /// flushes the sealed history store synchronously (used on backgrounding,
    /// termination, and panic wipe).
    func flushPersistedReadReceiptsSynchronously() {
        if readReceiptsDefaults.object(forKey: "sentReadReceipts") != nil {
            readReceiptsDefaults.removeObject(forKey: "sentReadReceipts")
        }
        flushPersistedPrivateHistorySynchronously()
    }

    // Nostr DMs we already sent a DELIVERED ack for, per receiving identity.
    // Single-writer: mutate only via `markGeoDeliveryAckSent(_:fromIdentity:)` below.
    @ObservationIgnored private(set) var sentGeoDeliveryAcks: Set<NostrInboundDMKey> = []

    // BitChat message IDs pre-inserted via NSE push handoff that still owe
    // their initial Nostr `DELIVERED` ACK once live relay replay arrives.
    // Persisted in `EncryptedHistoryStore` so an app restart before relay
    // replay still sends the ACK without re-acking older restored history.
    @ObservationIgnored private(set) var pendingPushHandoffAckIDs: Set<String> = []

    // Track app startup phase to prevent marking old messages as unread
    @ObservationIgnored var isStartupPhase = true

    // ConversationStore field audit bookkeeping (see auditConversationStore()):
    // runs on the read-receipt cleanup cadence, heartbeat sampled first +
    // every `TransportConfig.conversationStoreAuditLogInterval`th audit.
    @ObservationIgnored var storeAuditCount = 0
    @ObservationIgnored var storeAuditLastAppendCount = 0
    @ObservationIgnored var storeAuditLastTotalMessageCount = -1
    @ObservationIgnored var storeAuditLastConversationCount = -1

    // Track Nostr pubkey mappings for unknown senders
    // Single-writer: mutate only via `registerNostrKeyMapping` / `removeNostrKeyMappings` below.
    @ObservationIgnored private(set) var nostrKeyMapping: [PeerID: String] = [:]  // senderPeerID -> nostrPubkey
    /// Reverse index (`lowercasedPubkeyHex -> peerIDs`) kept in sync with
    /// `nostrKeyMapping` for O(1) lookup and removal without scanning geohash speakers.
    @ObservationIgnored private var nostrPeerIDsByLowercasedPubkey: [String: Set<PeerID>] = [:]

    // Track originating geohash per GeoDM conversation so replies and read
    // receipts sign with the thread's own per-geohash identity even if the user
    // has switched to `.mesh` or a different location channel.
    @ObservationIgnored private(set) var geoDMGeohashByPeerID: [PeerID: String] = [:]

    // MARK: - Single-Writer Intent Operations
    // Owner-side mutation paths for state the coordinator contexts may read
    // but not write directly. Each op is the sole way to mutate its backing
    // state, so check-then-mutate races between coordinators cannot occur.

    /// Records the Nostr pubkey behind a (possibly virtual) peer ID.
    @MainActor
    func registerNostrKeyMapping(_ pubkey: String, for peerID: PeerID) {
        registerNostrKeyMapping(pubkey, for: peerID, syncRoutes: true)
    }

    @MainActor
    func registerNostrKeyMapping(_ pubkey: String, for peerID: PeerID, syncRoutes: Bool) {
        let lowercased = pubkey.lowercased()
        if let previous = nostrKeyMapping[peerID] {
            let previousLower = previous.lowercased()
            if previousLower != lowercased {
                nostrPeerIDsByLowercasedPubkey[previousLower]?.remove(peerID)
                if nostrPeerIDsByLowercasedPubkey[previousLower]?.isEmpty == true {
                    nostrPeerIDsByLowercasedPubkey.removeValue(forKey: previousLower)
                }
            }
        }
        nostrKeyMapping[peerID] = pubkey
        nostrPeerIDsByLowercasedPubkey[lowercased, default: []].insert(peerID)
        if syncRoutes,
           NostrPeerInteropStore.shared.accountDMMode(
               for: peerID, mappedPubkey: pubkey, geohash: geoDMGeohashByPeerID[peerID]
           ) != nil {
            syncDirectNostrRoutes()
        }
    }

    /// Binds a GeoDM conversation key to the geohash whose derived identity owns it.
    /// The first binding stays: another geohash would sign the thread's next
    /// reply with a different location identity.
    @MainActor
    func registerGeoDMGeohash(_ geohash: String, for peerID: PeerID) {
        registerGeoDMGeohash(geohash, for: peerID, syncRoutes: true)
    }

    @MainActor
    func registerGeoDMGeohash(_ geohash: String, for peerID: PeerID, syncRoutes: Bool) {
        guard peerID.isGeoDM, !geohash.isEmpty, geoDMGeohashByPeerID[peerID] == nil else { return }
        geoDMGeohashByPeerID[peerID] = geohash
        if syncRoutes,
           let pubkey = nostrKeyMapping[peerID],
           NostrPeerInteropStore.shared.accountDMMode(for: peerID, mappedPubkey: pubkey, geohash: nil) != nil {
            syncDirectNostrRoutes()
        }
    }

    @MainActor
    func geohashForGeoDM(_ peerID: PeerID) -> String? {
        geoDMGeohashByPeerID[peerID]
    }

    @MainActor
    func removeGeoDMGeohash(for peerID: PeerID) {
        geoDMGeohashByPeerID.removeValue(forKey: peerID)
    }

    @MainActor
    func removeNostrKeyMapping(for peerID: PeerID) {
        if let previous = nostrKeyMapping.removeValue(forKey: peerID) {
            let lower = previous.lowercased()
            nostrPeerIDsByLowercasedPubkey[lower]?.remove(peerID)
            if nostrPeerIDsByLowercasedPubkey[lower]?.isEmpty == true {
                nostrPeerIDsByLowercasedPubkey.removeValue(forKey: lower)
            }
        }
    }

    @MainActor
    func clearNostrKeyMappingsForPanic() {
        nostrKeyMapping.removeAll()
        nostrPeerIDsByLowercasedPubkey.removeAll()
        geoDMGeohashByPeerID.removeAll()
    }

    @MainActor
    func clearGeoDeliveryAcksForPanic() {
        sentGeoDeliveryAcks.removeAll(keepingCapacity: false)
        pendingDeliveryReceipts.removeAll(keepingCapacity: false)
        let hadPending = !pendingPushHandoffAckIDs.isEmpty
        pendingPushHandoffAckIDs.removeAll(keepingCapacity: false)
        if hadPending {
            notifyReadStateMutated()
        }
    }

    @MainActor
    func clearDerivedGeoDeliveryAcks(preservingAccountPubkeyHex: String?) {
        let preserved = preservingAccountPubkeyHex?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        sentGeoDeliveryAcks = sentGeoDeliveryAcks.filter { $0.recipientPubkeyHex == preserved }
    }

    @MainActor
    func setPanicRecoveryBlocked(_ blocked: Bool) {
        panicRecoveryBlocked = blocked
    }

    /// Drops every key mapping that resolves to the given (lowercased) Nostr pubkey.
    @MainActor
    func removeNostrKeyMappings(matchingPubkeyHexLowercased hex: String) {
        guard let matchedPeerIDs = nostrPeerIDsByLowercasedPubkey.removeValue(forKey: hex) else {
            return
        }
        for key in matchedPeerIDs {
            nostrKeyMapping.removeValue(forKey: key)
            geoDMGeohashByPeerID.removeValue(forKey: key)
        }
    }

    /// O(1) lookup of all peer IDs mapped to a lowercased Nostr pubkey hex.
    @MainActor
    func mappedPeerIDs(forNostrPubkeyHexLowercased hex: String) -> Set<PeerID> {
        nostrPeerIDsByLowercasedPubkey[hex] ?? []
    }

    @MainActor
    private func notifyReadStateMutated() {
        guard !isRestoringPersistedHistory else { return }
        schedulePersistPrivateHistory()
    }

    /// Whether a read receipt has already been recorded for `messageID`.
    @MainActor
    func hasSentReadReceipt(_ messageID: String) -> Bool {
        sentReadReceipts.contains(messageID)
    }

    /// Records that a read receipt is being sent for `messageID`.
    /// Returns `false` when one was already recorded — the caller must skip sending.
    @MainActor
    @discardableResult
    func markReadReceiptSent(_ messageID: String) -> Bool {
        let inserted = sentReadReceipts.insert(messageID).inserted
        if inserted {
            notifyReadStateMutated()
        }
        return inserted
    }

    /// Whether the read of `messageID` was recorded with its READ withheld.
    @MainActor
    func hasWithheldReadReceipt(_ messageID: String) -> Bool {
        withheldReadReceipts.contains(messageID)
    }

    /// Records the read of `messageID` as handled without a READ, because
    /// receipts are off. Returns `false` when the read was already recorded
    /// (sent or withheld); a sent READ then stays a sent READ.
    @MainActor
    @discardableResult
    func markReadReceiptWithheld(_ messageID: String) -> Bool {
        guard sentReadReceipts.insert(messageID).inserted else { return false }
        withheldReadReceipts.insert(messageID)
        notifyReadStateMutated()
        return true
    }

    /// Restores withheld IDs from the sealed history snapshot.
    @MainActor
    func restoreWithheldReadReceipts(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        let beforeSent = sentReadReceipts.count
        let beforeWithheld = withheldReadReceipts.count
        sentReadReceipts.formUnion(ids)
        withheldReadReceipts.formUnion(ids)
        if sentReadReceipts.count != beforeSent || withheldReadReceipts.count != beforeWithheld {
            notifyReadStateMutated()
        }
    }

    /// Restores the scoped read records from the sealed history snapshot.
    @MainActor
    func restoreScopedReadReceipts(_ records: [ScopedReadReceipt], withheld: [ScopedReadReceipt]) {
        guard !records.isEmpty || !withheld.isEmpty else { return }
        let beforeScoped = scopedReadReceipts.count
        let beforeWithheld = scopedWithheldReadReceipts.count
        scopedReadReceipts.formUnion(records)
        scopedReadReceipts.formUnion(withheld)
        scopedWithheldReadReceipts.formUnion(withheld)
        if scopedReadReceipts.count != beforeScoped || scopedWithheldReadReceipts.count != beforeWithheld {
            notifyReadStateMutated()
        }
    }

    /// Clears all read tracking (panic wipe).
    @MainActor
    func clearReadReceiptsForPanic() {
        let hadAny = !sentReadReceipts.isEmpty
            || !withheldReadReceipts.isEmpty
            || !scopedReadReceipts.isEmpty
            || !scopedWithheldReadReceipts.isEmpty
        sentReadReceipts.removeAll()
        withheldReadReceipts.removeAll()
        scopedReadReceipts.removeAll()
        scopedWithheldReadReceipts.removeAll()
        pendingConfirmedPlainReadReceipts.removeAll()
        pendingConfirmedScopedReadReceipts.removeAll()
        migratedPendingReadTargets.removeAll()
        if hadAny {
            notifyReadStateMutated()
        }
    }

    // MARK: Read records per thread

    /// Whether the read of `messageID` in `peerID`'s thread is handled: its
    /// READ was sent, or withheld because receipts were off. A `nostr_`
    /// thread keeps its own records; other threads share the plain set.
    @MainActor
    func hasHandledRead(_ messageID: String, in peerID: PeerID) -> Bool {
        isReadHandled(messageID, threadID: ScopedReadReceipt.threadID(for: peerID))
    }

    /// Records that a READ for `messageID` in `peerID`'s thread is being sent.
    /// Returns `false` when that thread already recorded the read.
    @MainActor
    @discardableResult
    func markReadReceiptSent(_ messageID: String, in peerID: PeerID) -> Bool {
        recordHandledRead(messageID, threadID: ScopedReadReceipt.threadID(for: peerID), withheld: false)
    }

    /// Records the read of `messageID` in `peerID`'s thread as handled without
    /// a READ (receipts off). Returns `false` when the read was already recorded.
    @MainActor
    @discardableResult
    func markReadReceiptWithheld(_ messageID: String, in peerID: PeerID) -> Bool {
        recordHandledRead(messageID, threadID: ScopedReadReceipt.threadID(for: peerID), withheld: true)
    }

    /// Keeps handled reads handled when a `nostr_` account alias folds into
    /// its Noise-key thread, so no READ goes out twice for one message.
    @MainActor
    func carryReadRecords(from source: PeerID, to destination: PeerID) {
        let sourceThreadID = ScopedReadReceipt.threadID(for: source)
        let destinationThreadID = ScopedReadReceipt.threadID(for: destination)
        guard sourceThreadID != destinationThreadID else { return }
        var seen = Set<String>()
        var didMutate = false
        for message in privateMessages(for: source) {
            guard seen.insert(message.id).inserted,
                  isReadHandled(message.id, threadID: sourceThreadID) else { continue }
            if recordHandledReadWithoutNotify(
                message.id,
                threadID: destinationThreadID,
                withheld: isReadWithheld(message.id, threadID: sourceThreadID)
            ) {
                carryPendingReadState(
                    messageID: message.id,
                    sourceThreadID: sourceThreadID,
                    destination: destination,
                    destinationThreadID: destinationThreadID
                )
                didMutate = true
            }
        }
        for message in privateMessages(for: destination) {
            guard seen.insert(message.id).inserted,
                  isReadHandled(message.id, threadID: sourceThreadID) else { continue }
            if recordHandledReadWithoutNotify(
                message.id,
                threadID: destinationThreadID,
                withheld: isReadWithheld(message.id, threadID: sourceThreadID)
            ) {
                carryPendingReadState(
                    messageID: message.id,
                    sourceThreadID: sourceThreadID,
                    destination: destination,
                    destinationThreadID: destinationThreadID
                )
                didMutate = true
            }
        }
        if didMutate {
            notifyReadStateMutated()
        }
    }

    @MainActor
    private func carryPendingReadState(
        messageID: String,
        sourceThreadID: String?,
        destination: PeerID,
        destinationThreadID: String?
    ) {
        if let sourceThreadID {
            let sourceRecord = ScopedReadReceipt(threadID: sourceThreadID, messageID: messageID)
            guard pendingConfirmedScopedReadReceipts.contains(sourceRecord) else { return }
            if let destinationThreadID {
                pendingConfirmedScopedReadReceipts.insert(
                    ScopedReadReceipt(threadID: destinationThreadID, messageID: messageID)
                )
            } else {
                pendingConfirmedPlainReadReceipts.insert(messageID)
            }
            migratedPendingReadTargets[sourceRecord] = destination
        } else if let destinationThreadID, pendingConfirmedPlainReadReceipts.contains(messageID) {
            pendingConfirmedScopedReadReceipts.insert(
                ScopedReadReceipt(threadID: destinationThreadID, messageID: messageID)
            )
        }
    }

    @MainActor
    private func isReadHandled(_ messageID: String, threadID: String?) -> Bool {
        guard let threadID else { return sentReadReceipts.contains(messageID) }
        return scopedReadReceipts.contains(ScopedReadReceipt(threadID: threadID, messageID: messageID))
    }

    @MainActor
    private func isReadWithheld(_ messageID: String, threadID: String?) -> Bool {
        guard let threadID else { return withheldReadReceipts.contains(messageID) }
        return scopedWithheldReadReceipts.contains(ScopedReadReceipt(threadID: threadID, messageID: messageID))
    }

    @MainActor
    @discardableResult
    private func recordHandledReadWithoutNotify(_ messageID: String, threadID: String?, withheld: Bool) -> Bool {
        guard let threadID else {
            guard sentReadReceipts.insert(messageID).inserted else { return false }
            if withheld {
                withheldReadReceipts.insert(messageID)
            }
            return true
        }
        let record = ScopedReadReceipt(threadID: threadID, messageID: messageID)
        guard scopedReadReceipts.insert(record).inserted else { return false }
        if withheld {
            scopedWithheldReadReceipts.insert(record)
        }
        return true
    }

    @MainActor
    @discardableResult
    private func recordHandledRead(_ messageID: String, threadID: String?, withheld: Bool) -> Bool {
        let inserted = recordHandledReadWithoutNotify(messageID, threadID: threadID, withheld: withheld)
        if inserted {
            notifyReadStateMutated()
        }
        return inserted
    }

    /// Drops the `nostr_` thread records whose thread no longer holds the
    /// message. Returns the number of records removed.
    @MainActor
    func pruneStaleThreadReadRecords() -> Int {
        guard !scopedReadReceipts.isEmpty else { return 0 }
        let before = scopedReadReceipts.count
        let kept = scopedReadReceipts.filter { record in
            conversations.conversationsByID[.directPeer(PeerID(str: record.threadID))]?
                .containsMessage(withID: record.messageID) == true
        }
        let removed = before - kept.count
        if removed > 0 {
            scopedReadReceipts = kept
            scopedWithheldReadReceipts.formIntersection(kept)
            notifyReadStateMutated()
        }
        return removed
    }

    /// Records that the identity `identityPubkeyHex` is sending a Nostr
    /// DELIVERED ack for `messageID`. Returns `false` when that identity
    /// already recorded one — the caller must skip sending.
    @MainActor
    @discardableResult
    func markGeoDeliveryAckSent(_ messageID: String, fromIdentity identityPubkeyHex: String) -> Bool {
        sentGeoDeliveryAcks.insert(
            NostrInboundDMKey(messageID: messageID, recipientPubkeyHex: identityPubkeyHex)
        ).inserted
    }

    /// Whether the identity `identityPubkeyHex` sent a DELIVERED ack for `messageID`.
    @MainActor
    func hasSentGeoDeliveryAck(_ messageID: String, fromIdentity identityPubkeyHex: String) -> Bool {
        sentGeoDeliveryAcks.contains(NostrInboundDMKey(messageID: messageID, recipientPubkeyHex: identityPubkeyHex))
    }

    /// Removes a recorded Nostr DELIVERED ack marker after a failed NIP-01 `OK`
    /// so the ACK can be retried cleanly on reconnect/backoff.
    @MainActor
    func unmarkGeoDeliveryAckSent(_ messageID: String, fromIdentity identityPubkeyHex: String) {
        sentGeoDeliveryAcks.remove(
            NostrInboundDMKey(messageID: messageID, recipientPubkeyHex: identityPubkeyHex)
        )
    }

    /// Buffers an authenticated DELIVERED/READ receipt that arrived before
    /// initial encrypted history restore completed. Upgrades `.delivered` to
    /// `.read` if both arrive while restore is pending.
    @MainActor
    func bufferPendingDeliveryReceipt(
        messageID: String,
        status: DeliveryStatus,
        from peerIDAliases: Set<PeerID>
    ) {
        bufferPendingDeliveryReceipt(
            messageID: messageID,
            status: status,
            from: peerIDAliases,
            senderPubkey: nil,
            isAccountScoped: true
        )
    }

    @MainActor
    func bufferPendingDeliveryReceipt(
        messageID: String,
        status: DeliveryStatus,
        from peerIDAliases: Set<PeerID>,
        senderPubkey: String?,
        isAccountScoped: Bool
    ) {
        guard !peerIDAliases.isEmpty else { return }
        let normalizedPubkey = isAccountScoped ? senderPubkey?.lowercased() : nil
        // Only coalesce buffered entries for the same message ID when they share
        // the same scope (account vs location GeoDM) AND an authenticated peer
        // alias or account Nostr pubkey; disjoint peers or distinct location vs
        // account threads stay isolated.
        if let index = pendingDeliveryReceipts.firstIndex(where: { existing in
            guard existing.messageID == messageID,
                  existing.isAccountScoped == isAccountScoped else { return false }
            if !existing.peerIDAliases.isDisjoint(with: peerIDAliases) {
                return true
            }
            if isAccountScoped,
               let normalizedPubkey,
               let existingPubkey = existing.senderPubkey?.lowercased(),
               normalizedPubkey == existingPubkey {
                return true
            }
            return false
        }) {
            pendingDeliveryReceipts[index].peerIDAliases.formUnion(peerIDAliases)
            if let normalizedPubkey, pendingDeliveryReceipts[index].senderPubkey == nil {
                pendingDeliveryReceipts[index].senderPubkey = normalizedPubkey
            }
            if case .read = status {
                pendingDeliveryReceipts[index].status = status
            }
            return
        }
        if pendingDeliveryReceipts.count >= Self.pendingDeliveryReceiptCap {
            pendingDeliveryReceipts.removeFirst()
        }
        pendingDeliveryReceipts.append(
            PendingDeliveryReceipt(
                messageID: messageID,
                status: status,
                peerIDAliases: peerIDAliases,
                senderPubkey: normalizedPubkey,
                isAccountScoped: isAccountScoped
            )
        )
    }

    @MainActor
    func clearPendingDeliveryReceipts() {
        pendingDeliveryReceipts.removeAll(keepingCapacity: false)
    }

    /// Replays any authenticated DELIVERED/READ receipts buffered before
    /// encrypted history finished loading. Returns `true` if at least one
    /// restored outgoing message upgraded its delivery status.
    @MainActor
    @discardableResult
    func replayPendingDeliveryReceiptsAfterHistoryRestore() -> Bool {
        guard !pendingDeliveryReceipts.isEmpty else { return false }
        let buffered = pendingDeliveryReceipts
        pendingDeliveryReceipts.removeAll(keepingCapacity: true)
        var appliedAny = false
        for receipt in buffered {
            guard receipt.isAccountScoped else {
                // Location-scoped GeoDM receipt: preserve the exact geohash-qualified
                // thread scope and never expand into account aliases or clear account outboxes.
                let scopedAliases = receipt.peerIDAliases
                if isOutgoingPrivateMessage(receipt.messageID, toAny: scopedAliases),
                   conversations.setDeliveryStatus(
                       receipt.status,
                       forMessageID: receipt.messageID,
                       inDirectPeerAliases: scopedAliases
                   ) {
                    confirmPrivateMediaDelivery(receipt.messageID)
                    appliedAny = true
                }
                continue
            }
            var expanded = receipt.peerIDAliases
            for alias in receipt.peerIDAliases {
                if let noiseKey = alias.noiseKey ?? noisePublicKey(for: alias),
                   noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
                    let stable = PeerID(hexData: noiseKey)
                    expanded.insert(stable)
                    expanded.insert(stable.toShort())
                } else if alias.isShort, let stable = offlineStablePeerID(for: alias) {
                    expanded.insert(stable)
                }
            }
            if let pubkey = receipt.senderPubkey?.lowercased() {
                expanded.insert(PeerID(nostr_: pubkey))
                if let noiseKey = favoriteNoiseKey(forNostrPubkey: pubkey) {
                    let stable = PeerID(hexData: noiseKey)
                    expanded.insert(stable)
                    expanded.insert(stable.toShort())
                }
                for mapped in mappedPeerIDs(forNostrPubkeyHexLowercased: pubkey)
                where geoDMGeohashByPeerID[mapped] == nil {
                    expanded.insert(mapped)
                }
            }
            if deliveryCoordinator.updateAcknowledgedMessageDeliveryStatus(
                receipt.messageID,
                status: receipt.status,
                from: expanded
            ) {
                appliedAny = true
            }
        }
        return appliedAny
    }

    /// Records that `messageID` was pre-inserted via NSE push handoff and still
    /// needs its initial Nostr `DELIVERED` ACK once relay replay arrives.
    @MainActor
    func recordPendingPushHandoffAck(_ messageID: String) {
        if pendingPushHandoffAckIDs.count >= EncryptedHistoryStore.maxPendingPushHandoffAckIDs,
           !pendingPushHandoffAckIDs.contains(messageID) {
            pendingPushHandoffAckIDs.removeAll(keepingCapacity: true)
        }
        if pendingPushHandoffAckIDs.insert(messageID).inserted {
            notifyReadStateMutated()
        }
    }

    @MainActor
    func hasPendingPushHandoffAck(_ messageID: String) -> Bool {
        pendingPushHandoffAckIDs.contains(messageID)
    }

    /// Consumes a pending push-handoff ACK flag for `messageID`, returning `true`
    /// when a live `DELIVERED` ACK is still owed.
    @MainActor
    @discardableResult
    func consumePendingPushHandoffAck(_ messageID: String) -> Bool {
        guard pendingPushHandoffAckIDs.remove(messageID) != nil else { return false }
        notifyReadStateMutated()
        return true
    }

    /// Restores pending push-handoff ACK IDs from the sealed history snapshot,
    /// skipping any message not present in `validMessageIDs` or already ACKed
    /// during this session before async load settled.
    @MainActor
    func restorePendingPushHandoffAcks(_ ids: [String], validMessageIDs: Set<String>) {
        guard !ids.isEmpty else { return }
        let alreadyAckedIDs = Set(sentGeoDeliveryAcks.map(\.messageID))
        var didMutate = false
        for id in ids where validMessageIDs.contains(id) && !alreadyAckedIDs.contains(id) {
            if pendingPushHandoffAckIDs.insert(id).inserted {
                didMutate = true
            }
        }
        if didMutate {
            notifyReadStateMutated()
        }
    }

    /// Restores pending push-handoff ACK IDs from the sealed history snapshot,
    /// validating each ID via O(1) store index lookup instead of materializing
    /// all direct message IDs across every conversation.
    @MainActor
    func restorePendingPushHandoffAcks(_ ids: [String], isMessagePresent: (String) -> Bool) {
        guard !ids.isEmpty else { return }
        let alreadyAckedIDs = sentGeoDeliveryAcks.isEmpty ? Set<String>() : Set(sentGeoDeliveryAcks.map(\.messageID))
        var didMutate = false
        for id in ids where isMessagePresent(id) && !alreadyAckedIDs.contains(id) {
            if pendingPushHandoffAckIDs.insert(id).inserted {
                didMutate = true
            }
        }
        if didMutate {
            notifyReadStateMutated()
        }
    }

    /// Forgets that read receipts were sent for `ids` so READ acks can be
    /// re-sent after the peer reconnects. Withheld IDs stay recorded: no
    /// READ was sent for them, so there is nothing to re-send. Both callers
    /// are mesh events, so `nostr_` thread records are never touched here.
    @MainActor
    func unmarkReadReceiptsSent(_ ids: [String]) {
        guard !ids.isEmpty, !sentReadReceipts.isEmpty else { return }
        var didRemove = false
        for id in ids where !withheldReadReceipts.contains(id) {
            if sentReadReceipts.remove(id) != nil {
                didRemove = true
            }
            pendingConfirmedPlainReadReceipts.remove(id)
        }
        if didRemove {
            notifyReadStateMutated()
        }
    }

    /// Forgets a single unconfirmed Nostr READ receipt in `peerID`'s thread
    /// scope (plain or `nostr_`-scoped) so it retries on reconnect/chat-open.
    /// Withheld reads are never unmarked.
    @MainActor
    func unmarkReadReceiptSent(_ messageID: String, in peerID: PeerID?) {
        var didRemove = false
        if let peerID, let threadID = ScopedReadReceipt.threadID(for: peerID) {
            let record = ScopedReadReceipt(threadID: threadID, messageID: messageID)
            pendingConfirmedScopedReadReceipts.remove(record)
            if !scopedWithheldReadReceipts.contains(record),
               scopedReadReceipts.remove(record) != nil {
                didRemove = true
            }
        } else {
            pendingConfirmedPlainReadReceipts.remove(messageID)
            if !withheldReadReceipts.contains(messageID),
               sentReadReceipts.remove(messageID) != nil {
                didRemove = true
            }
            if let peerID, let nostrAlias = peerIdentityCoordinator.accountNostrPeerID(for: peerID),
               let threadID = ScopedReadReceipt.threadID(for: nostrAlias) {
                let record = ScopedReadReceipt(threadID: threadID, messageID: messageID)
                pendingConfirmedScopedReadReceipts.remove(record)
                if !scopedWithheldReadReceipts.contains(record),
                   scopedReadReceipts.remove(record) != nil {
                    didRemove = true
                }
            }
        }
        if didRemove {
            notifyReadStateMutated()
        }
    }

    /// Wires confirmed Nostr ACK tracking onto `transport` so failed READ
    /// receipts unmark for retry, unconfirmed READs are never persisted as
    /// sent across crashes, and failed DELIVERED ACKs re-queue cleanly.
    @MainActor
    func configureNostrAckCallbacks(on transport: NostrTransport) {
        transport.onReadReceiptEnqueued = { [weak self] messageID, peerID in
            guard let self else { return }
            if let peerID, let threadID = ScopedReadReceipt.threadID(for: peerID) {
                self.pendingConfirmedScopedReadReceipts.insert(
                    ScopedReadReceipt(threadID: threadID, messageID: messageID)
                )
            } else {
                self.pendingConfirmedPlainReadReceipts.insert(messageID)
                if let peerID,
                   let nostrAlias = self.peerIdentityCoordinator.accountNostrPeerID(for: peerID),
                   let threadID = ScopedReadReceipt.threadID(for: nostrAlias) {
                    self.pendingConfirmedScopedReadReceipts.insert(
                        ScopedReadReceipt(threadID: threadID, messageID: messageID)
                    )
                }
            }
        }
        transport.onReadReceiptCompleted = { [weak self] messageID, peerID, accepted, suppressedByPolicy in
            guard let self else { return }
            var migratedDestination: PeerID?
            var clearedPending = false
            var markedWithheld = false
            if let peerID, let threadID = ScopedReadReceipt.threadID(for: peerID) {
                let record = ScopedReadReceipt(threadID: threadID, messageID: messageID)
                clearedPending = self.pendingConfirmedScopedReadReceipts.remove(record) != nil
                if suppressedByPolicy, self.scopedReadReceipts.contains(record) {
                    markedWithheld = self.scopedWithheldReadReceipts.insert(record).inserted
                }
                if let migrated = self.migratedPendingReadTargets.removeValue(forKey: record) {
                    migratedDestination = migrated
                    if let migratedThreadID = ScopedReadReceipt.threadID(for: migrated) {
                        let migratedRecord = ScopedReadReceipt(threadID: migratedThreadID, messageID: messageID)
                        if self.pendingConfirmedScopedReadReceipts.remove(migratedRecord) != nil {
                            clearedPending = true
                        }
                        if suppressedByPolicy, self.scopedReadReceipts.contains(migratedRecord) {
                            markedWithheld = self.scopedWithheldReadReceipts.insert(migratedRecord).inserted || markedWithheld
                        }
                    } else {
                        if self.pendingConfirmedPlainReadReceipts.remove(messageID) != nil {
                            clearedPending = true
                        }
                        if suppressedByPolicy, self.sentReadReceipts.contains(messageID) {
                            markedWithheld = self.withheldReadReceipts.insert(messageID).inserted || markedWithheld
                        }
                    }
                }
            } else {
                if self.pendingConfirmedPlainReadReceipts.remove(messageID) != nil {
                    clearedPending = true
                }
                if suppressedByPolicy, self.sentReadReceipts.contains(messageID) {
                    markedWithheld = self.withheldReadReceipts.insert(messageID).inserted || markedWithheld
                }
                if let peerID,
                   let nostrAlias = self.peerIdentityCoordinator.accountNostrPeerID(for: peerID),
                   let threadID = ScopedReadReceipt.threadID(for: nostrAlias) {
                    let record = ScopedReadReceipt(threadID: threadID, messageID: messageID)
                    if self.pendingConfirmedScopedReadReceipts.remove(record) != nil {
                        clearedPending = true
                    }
                    if suppressedByPolicy, self.scopedReadReceipts.contains(record) {
                        markedWithheld = self.scopedWithheldReadReceipts.insert(record).inserted || markedWithheld
                    }
                }
            }
            if accepted || suppressedByPolicy {
                if clearedPending || markedWithheld {
                    self.notifyReadStateMutated()
                }
            } else {
                self.unmarkReadReceiptSent(messageID, in: peerID)
                if let migratedDestination {
                    self.unmarkReadReceiptSent(messageID, in: migratedDestination)
                }
            }
        }
        transport.onDeliveryAckSendFailed = { [weak self] failure in
            guard let self else { return }
            switch failure {
            case .geohash(let messageID, let recipientHex, let identity):
                self.privateConversationCoordinator.handleDeliveryAckSendFailed(
                    messageID: messageID,
                    senderPubKey: recipientHex,
                    from: identity
                )
            case .direct(let messageID, let peerID):
                guard self.conversations.directPeerID(forMessageID: messageID) != nil else { return }
                self.recordPendingPushHandoffAck(messageID)
                if let npub = self.messageRouter.nostrTransport?.resolveRecipientNpub(for: peerID),
                   let recipientHex = FavoritesPersistenceService.nostrPubkeyHex(from: npub),
                   let identity = self.currentNostrIdentity() {
                    self.privateConversationCoordinator.handleDeliveryAckSendFailed(
                        messageID: messageID,
                        senderPubKey: recipientHex,
                        from: identity,
                        in: peerID,
                        consumesPushHandoffAck: true
                    )
                }
            }
        }
    }

    /// Drops every recorded read receipt whose message ID is no longer valid,
    /// and every `nostr_` thread record whose thread no longer holds its
    /// message. Returns the number of records removed.
    @MainActor
    func pruneSentReadReceipts(keeping validMessageIDs: Set<String>) -> Int {
        var didMutate = false
        if !pendingPushHandoffAckIDs.isEmpty {
            let beforePending = pendingPushHandoffAckIDs.count
            pendingPushHandoffAckIDs = pendingPushHandoffAckIDs.filter { id in
                conversations.directPeerID(forMessageID: id) != nil
            }
            if pendingPushHandoffAckIDs.count != beforePending {
                didMutate = true
            }
        }
        let threadRecordsRemoved = pruneStaleThreadReadRecords()
        guard !sentReadReceipts.isEmpty else {
            if didMutate { notifyReadStateMutated() }
            return threadRecordsRemoved
        }
        let kept = sentReadReceipts.intersection(validMessageIDs)
        let removed = sentReadReceipts.count - kept.count
        if removed > 0 {
            sentReadReceipts = kept
            withheldReadReceipts.formIntersection(kept)
            didMutate = true
        }
        if didMutate {
            notifyReadStateMutated()
        }
        return removed + threadRecordsRemoved
    }

    /// Drops `ids` from both read sets (stale-receipt pruning).
    @MainActor
    func removeReadReceipts(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        var didMutate = false
        for id in ids {
            if sentReadReceipts.remove(id) != nil { didMutate = true }
            if withheldReadReceipts.remove(id) != nil { didMutate = true }
        }
        if didMutate {
            notifyReadStateMutated()
        }
    }

    @MainActor
    func setGeoChatSubscriptionID(_ id: String?) {
        geoSubscriptionID = id
    }

    @MainActor
    func setGeoDmSubscriptionID(_ id: String?) {
        geoDmSubscriptionID = id
    }

    @MainActor
    func addGeoSamplingSub(_ subID: String, forGeohash geohash: String) {
        geoSamplingSubs[subID] = geohash
    }

    @MainActor
    func removeGeoSamplingSub(_ subID: String) {
        geoSamplingSubs.removeValue(forKey: subID)
    }

    /// Clears all sampling subscriptions and returns the removed subscription IDs
    /// so the caller can unsubscribe them from the relay manager.
    @MainActor
    func clearGeoSamplingSubs() -> [String] {
        let subIDs = Array(geoSamplingSubs.keys)
        geoSamplingSubs.removeAll()
        return subIDs
    }

    /// Moves the open private chat to `newPeerID` when the current selection is
    /// one of the peer IDs being migrated away (side-effectful: re-targets the
    /// private chat session — fingerprint refresh, read receipts).
    ///
    /// Note: when this runs after a store `migrateConversation`, the store has
    /// already handed the selection itself off to `newPeerID` (and the manager
    /// mirrors it), so a selection that reads `newPeerID` is also re-targeted
    /// to run the session side effects. Selections on unrelated peers are
    /// untouched.
    @MainActor
    func handOffSelectedPrivateChat(from oldPeerIDs: [PeerID], to newPeerID: PeerID) {
        guard oldPeerIDs.contains(where: { selectedPrivateChatPeer == $0 })
                || selectedPrivateChatPeer == newPeerID else { return }
        selectedPrivateChatPeer = newPeerID
    }

    // MARK: - Initialization

    @MainActor
    convenience init(
        keychain: KeychainManagerProtocol,
        idBridge: NostrIdentityBridge,
        identityManager: SecureIdentityStateManagerProtocol,
        conversations: ConversationStore? = nil,
        peerIdentityStore: PeerIdentityStore? = nil,
        locationPresenceStore: LocationPresenceStore? = nil,
        locationManager: LocationChannelManager = .shared,
        userDefaults: UserDefaults = .standard,
        readReceiptsDefaults: UserDefaults? = nil,
        nostrTransport: NostrTransport? = nil,
        nostrActivationAllowed: @escaping @MainActor () -> Bool = { NetworkActivationService.shared.activationAllowed }
    ) {
        let livePanicRecoveryOperations = PanicRecoveryOperations.live()
        enum PanicPreflightStatus {
            case clear
            case pending
            case indeterminate(Error)
        }
        let preflightStatus: PanicPreflightStatus
        do {
            preflightStatus = try livePanicRecoveryOperations.isPending() ? .pending : .clear
        } catch {
            preflightStatus = .indeterminate(error)
        }
        let startSuspendedForRecovery: Bool
        switch preflightStatus {
        case .clear:
            startSuspendedForRecovery = false
        case .pending, .indeterminate:
            startSuspendedForRecovery = true
        }
        // Preserve the preflight decision used to defer CoreBluetooth on the
        // initial check:
        // - `.pending` affirms a user-initiated wipe so startup completes it.
        // - `.indeterminate` rethrows the lookup failure so startup suspends
        //   sensitive services WITHOUT initiating an unsolicited destructive
        //   wipe, while subsequent retries can re-query live storage.
        final class PreflightLatch: @unchecked Sendable {
            private let lock = NSLock()
            private var consumed = false
            func take(_ status: PanicPreflightStatus) -> PanicPreflightStatus? {
                lock.lock()
                defer { lock.unlock() }
                guard !consumed else { return nil }
                consumed = true
                return status
            }
        }
        let preflightLatch = PreflightLatch()
        let panicRecoveryOperations = PanicRecoveryOperations(
            isPending: {
                if let initial = preflightLatch.take(preflightStatus) {
                    switch initial {
                    case .pending:
                        return true
                    case .indeterminate(let error):
                        throw error
                    case .clear:
                        return false
                    }
                }
                return try livePanicRecoveryOperations.isPending()
            },
            begin: livePanicRecoveryOperations.begin,
            wipeMedia: livePanicRecoveryOperations.wipeMedia,
            wipeTransientContainers: livePanicRecoveryOperations.wipeTransientContainers,
            complete: livePanicRecoveryOperations.complete
        )
        let meshService = BLEService(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            startSuspendedForPanicRecovery: startSuspendedForRecovery
        )
        self.init(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            transport: meshService,
            conversations: conversations,
            peerIdentityStore: peerIdentityStore ?? PeerIdentityStore(),
            locationPresenceStore: locationPresenceStore ?? LocationPresenceStore(),
            locationManager: locationManager,
            userDefaults: userDefaults,
            readReceiptsDefaults: readReceiptsDefaults,
            outboxStore: MessageOutboxStore(keychain: keychain, defaults: userDefaults),
            nostrTransport: nostrTransport,
            nostrActivationAllowed: nostrActivationAllowed,
            panicRecoveryOperations: panicRecoveryOperations,
            panicNetworkLifecycle: .live
        )
    }

    /// Testable initializer that accepts a Transport dependency.
    /// Use this initializer for unit testing with MockTransport.
    @MainActor
    init(
        keychain: KeychainManagerProtocol,
        idBridge: NostrIdentityBridge,
        identityManager: SecureIdentityStateManagerProtocol,
        transport: Transport,
        conversations: ConversationStore? = nil,
        peerIdentityStore: PeerIdentityStore? = nil,
        locationPresenceStore: LocationPresenceStore? = nil,
        locationManager: LocationChannelManager = .shared,
        favoritesService: FavoritesPersistenceService = .shared,
        userDefaults: UserDefaults = .standard,
        readReceiptsDefaults: UserDefaults? = nil,
        outboxStore: MessageOutboxStore? = nil,
        encryptedHistoryStore: EncryptedHistoryStore? = nil,
        nostrPeerRouteStore: NostrPeerRouteStore? = nil,
        nostrTransport: NostrTransport? = nil,
        nostrActivationAllowed: @escaping @MainActor () -> Bool = {
            TestEnvironment.isRunningTests ? true : NetworkActivationService.shared.activationAllowed
        },
        notificationService: NotificationService = .shared,
        panicMediaWipe: (() throws -> Void)? = nil,
        panicRecoveryOperations: PanicRecoveryOperations? = nil,
        panicNetworkLifecycle: PanicNetworkLifecycle = .noop,
        panicNotificationOperations: PanicNotificationOperations = .live
    ) {
        let conversations = conversations ?? ConversationStore()
        let peerIdentityStore = peerIdentityStore ?? PeerIdentityStore()
        let locationPresenceStore = locationPresenceStore ?? LocationPresenceStore()
        let services = ChatViewModelServiceBundle(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            meshService: transport,
            favoritesService: favoritesService,
            outboxStore: outboxStore,
            nostrTransport: nostrTransport
        )

        self.keychain = keychain
        self.userDefaults = userDefaults
        self.panicRecoveryOperations = panicRecoveryOperations
            ?? .ephemeral(wipeMedia: panicMediaWipe ?? {})
        self.panicNetworkLifecycle = panicNetworkLifecycle
        self.panicNotificationOperations = panicNotificationOperations
        self.isNostrActivationAllowed = nostrActivationAllowed
        self.groupStore = GroupStore(
            keychain: keychain,
            persistsToDisk: !TestEnvironment.isRunningTests,
            defaults: userDefaults,
            loadSynchronously: TestEnvironment.isRunningTests
        )
        self.groupOutboxStore = GroupOutboxStore(
            keychain: keychain,
            persistsToDisk: !TestEnvironment.isRunningTests,
            defaults: userDefaults
        )
        self.nostrPeerRouteStore = nostrPeerRouteStore ?? NostrPeerRouteStore(
            keychain: keychain,
            persistsToDisk: !TestEnvironment.isRunningTests,
            persistenceEnabledProvider: { [userDefaults] in
                PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults)
            }
        )
        self.encryptedHistoryStore = encryptedHistoryStore ?? EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: !TestEnvironment.isRunningTests,
            onTimerBecameEphemeral: {
                #if os(iOS)
                if !TestEnvironment.isRunningTests {
                    PrivacyScreen.clearCachedSnapshots()
                }
                #endif
            },
            persistenceEnabledProvider: { PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults) }
        )
        self.notificationService = notificationService
        self.idBridge = idBridge
        let initialSeedState = idBridge.persistedDeviceSeedState()
        self.lastObservedDeviceSeedState = initialSeedState
        if case .present(let initialFingerprint) = initialSeedState {
            idBridge.recordMaterializedDeviceSeedFingerprint(initialFingerprint)
        }
        self.identityManager = identityManager
        self.conversations = conversations
        self.peerIdentityStore = peerIdentityStore
        self.locationPresenceStore = locationPresenceStore
        self.locationManager = locationManager
        self.meshService = transport
        self.commandProcessor = services.commandProcessor
        self.messageRouter = services.messageRouter
        self.privateChatManager = services.privateChatManager
        self.unifiedPeerService = services.unifiedPeerService
        self.autocompleteService = services.autocompleteService
        self.deduplicationService = services.deduplicationService
        self.publicMessagePipeline = services.publicMessagePipeline
        let resolvedReadReceipts: (defaults: UserDefaults, suiteName: String?)
        if let readReceiptsDefaults {
            resolvedReadReceipts = (readReceiptsDefaults, nil)
        } else {
            resolvedReadReceipts = Self.makeDefaultReadReceiptsDefaults()
        }
        self.readReceiptsDefaults = resolvedReadReceipts.defaults
        self.ephemeralReadReceiptsSuiteName = resolvedReadReceipts.suiteName
        self.sentReadReceipts = ChatViewModelBootstrapper.loadPersistedReadReceipts(userDefaults: resolvedReadReceipts.defaults)

        self.messageRouter.isNostrDeliveryAllowed = { [weak self] in
            guard let self else { return false }
            return self.networkActivationAllowed && self.isNostrActivationAllowed()
        }
        self.messageRouter.shouldPersistOutboxForPeer = { [weak self] peerID in
            guard let self else { return false }
            return self.encryptedHistoryStore.timer(for: peerID) != .ephemeral
        }

        // Changes touching the ACTIVE public conversation invalidate the
        // derived `messages` cache before readers re-read it.
        conversations.changes
            .sink { [weak self] change in
                guard let self else { return }
                if self.changeAffectsActivePublicConversation(change) {
                    self.visibleMessagesCache = nil
                }
                switch change {
                case .cleared(.direct(let handle)), .removed(.direct(let handle)):
                    self.privateConversationCoordinator.discardPendingGeohashDMs(for: handle.routingPeerID)
                case .messageRemoved(.direct, let messageID):
                    self.privateConversationCoordinator.discardPendingGeohashDM(messageID: messageID)
                default:
                    break
                }
                if !self.isRestoringPersistedHistory && self.changeAffectsDirectConversation(change) {
                    self.pruneExpiredIfIncomingDirectChange(change)
                    self.scheduleNextExpirationSweep()
                    self.schedulePersistPrivateHistory()
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: SecureIdentityStateManager.blockedUsersDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.privateConversationCoordinator.pruneBlockedPendingGeohashDMs()
            }
            .store(in: &cancellables)

        enum StartupRecoveryDisposition {
            case clear
            case pending
            case indeterminate
        }
        let recoveryDisposition: StartupRecoveryDisposition
        do {
            recoveryDisposition = try self.panicRecoveryOperations.isPending() ? .pending : .clear
        } catch {
            // A storage lookup failure is NOT affirmative evidence that the
            // user requested a panic wipe. Fail safe by suspending sensitive
            // transports/network until storage becomes readable rather than
            // destroying identity, history, groups, and wallet state.
            recoveryDisposition = .indeterminate
            SecureLogger.error(
                "Could not determine panic-recovery state; suspending services without wiping until storage is readable: \(error)",
                category: .security
            )
        }

        switch recoveryDisposition {
        case .pending:
            SecureLogger.warning(
                "Pending panic recovery detected; wiping before runtime services start",
                category: .security
            )
            _ = panicClearAllData(restartServices: false)
        case .indeterminate:
            setPanicRecoveryBlocked(true)
        case .clear:
            break
        }

        // Eagerly initialize coordinators before transports attach so an
        // off-main event delivery cannot race Swift lazy var init.
        _ = transportEventCoordinator
        _ = peerListCoordinator

        if networkActivationAllowed {
            restorePersistedPrivateHistoryIfEnabled()
            ChatViewModelBootstrapper(viewModel: self).configure()
        }
    }

    deinit {
        if let suiteName = ephemeralReadReceiptsSuiteName {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
    }

    /// Tracks whether the app is currently active in the foreground so an open
    /// DM does not emit read receipts or suppress alerts while backgrounded or
    /// locked. Defaults to `true` for headless tests and foreground launch.
    @ObservationIgnored var isAppActive: Bool = true

}
