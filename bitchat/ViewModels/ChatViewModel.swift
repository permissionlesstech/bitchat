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
import Synchronization
import SwiftUI
import Combine
import CommonCrypto
import CoreBluetooth
#if os(iOS)
import UIKit
#endif
import UniformTypeIdentifiers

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
    @ObservationIgnored var geoSubscriptionID: String? = nil
    @ObservationIgnored var geoDmSubscriptionID: String? = nil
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
    /// Received-media message IDs whose deletion a cleanup could not commit.
    /// The next cleanup sends them again. In memory only.
    @ObservationIgnored @MainActor var uncommittedPrivateMediaDeletionIDs: Set<String> = []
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
    @ObservationIgnored var geoSamplingSubs: [String: String] = [:] // subID -> geohash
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
    /// Observed, because the identity store waits for the first restore to
    /// end, and a read that was cancelled ends it without any other change.
    var isInitialPrivateHistoryRestorePending = false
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
    @ObservationIgnored var withheldReadReceipts: Set<String> = []

    /// Whether Stealth Mode is currently active for this app's privacy posture.
    var isStealthMode: Bool {
        PrivacyModeSettings.currentMode(in: userDefaults) == .stealth
    }

    // Handled reads in `nostr_` threads, kept per thread (see
    // `ScopedReadReceipt`). Persisted next to `sentReadReceipts` in the
    // sealed history snapshot.
    @ObservationIgnored var scopedReadReceipts: Set<ScopedReadReceipt> = []

    // The subset of `scopedReadReceipts` whose READ was withheld, never sent.
    @ObservationIgnored var scopedWithheldReadReceipts: Set<ScopedReadReceipt> = []

    // Nostr READ receipts currently queued/in-flight awaiting NIP-01 `OK`.
    // Excluded from disk snapshots while read receipts remain enabled so a
    // crash/termination before relay confirmation never permanently burns them.
    @ObservationIgnored var pendingConfirmedPlainReadReceipts: Set<String> = []
    @ObservationIgnored var pendingConfirmedScopedReadReceipts: Set<ScopedReadReceipt> = []
    /// Tracks scoped pending READ records whose handled marker migrated into a
    /// consolidated alias thread (e.g. `nostr_` → Noise-key) while still
    /// awaiting NIP-01 `OK`, so settlement reconciles both scopes.
    @ObservationIgnored var migratedPendingReadTargets: [ScopedReadReceipt: PeerID] = [:]

    /// Authenticated DELIVERED/READ receipt that arrived before initial
    /// encrypted history restore finished (cold launch or locked-screen wake).
    struct PendingDeliveryReceipt {
        let messageID: String
        var status: DeliveryStatus
        var peerIDAliases: Set<PeerID>
        var senderPubkey: String?
        let isAccountScoped: Bool
    }
    static let pendingDeliveryReceiptCap = 256
    @ObservationIgnored var pendingDeliveryReceipts: [PendingDeliveryReceipt] = []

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

    // Nostr DMs we already sent a DELIVERED ack for, per receiving identity.
    // Single-writer: mutate only via `markGeoDeliveryAckSent(_:fromIdentity:)` below.
    @ObservationIgnored var sentGeoDeliveryAcks: Set<NostrInboundDMKey> = []

    // BitChat message IDs pre-inserted via NSE push handoff that still owe
    // their initial Nostr `DELIVERED` ACK once live relay replay arrives.
    // Persisted in `EncryptedHistoryStore` so an app restart before relay
    // replay still sends the ACK without re-acking older restored history.
    @ObservationIgnored var pendingPushHandoffAckIDs: Set<String> = []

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
    @ObservationIgnored var nostrKeyMapping: [PeerID: String] = [:]  // senderPeerID -> nostrPubkey
    /// Reverse index (`lowercasedPubkeyHex -> peerIDs`) kept in sync with
    /// `nostrKeyMapping` for O(1) lookup and removal without scanning geohash speakers.
    @ObservationIgnored var nostrPeerIDsByLowercasedPubkey: [String: Set<PeerID>] = [:]

    // Track originating geohash per GeoDM conversation so replies and read
    // receipts sign with the thread's own per-geohash identity even if the user
    // has switched to `.mesh` or a different location channel.
    @ObservationIgnored var geoDMGeohashByPeerID: [PeerID: String] = [:]


    func setPanicRecoveryBlocked(_ blocked: Bool) {
        panicRecoveryBlocked = blocked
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
        final class PreflightLatch: Sendable {
            private let consumed = Mutex(false)

            func take(_ status: PanicPreflightStatus) -> PanicPreflightStatus? {
                consumed.withLock { alreadyConsumed in
                    guard !alreadyConsumed else { return nil }
                    alreadyConsumed = true
                    return status
                }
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
        // Both outboxes follow a chat's RAM-only setting, also when the chat
        // is known under another routing ID than the one its queue is keyed by.
        self.messageRouter.shouldPersistOutboxForPeer = { [weak self] peerID in
            guard let self else { return false }
            return !self.isRAMOnlyConversation(for: peerID)
        }
        self.groupOutboxStore?.isRAMOnlyGroup = { [weak self] groupID in
            guard let self else { return true }
            return self.isRAMOnlyConversation(for: PeerID(groupID: groupID))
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
                self?.dropQueuedDMsToBlockedPeers()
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
