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
/// - **BitchatDelegate**: Receives messages and events from BLEService
/// - **State Manager**: Maintains all UI-relevant state with @Published properties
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
/// - All @Published properties trigger UI updates on main thread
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
import SwiftUI
import Combine
import CommonCrypto
import CoreBluetooth
#if os(iOS)
import UIKit
#endif
import UniformTypeIdentifiers

struct PanicNetworkLifecycle {
    let stop: @MainActor () -> Void
    let restart: @MainActor () -> Void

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

/// Manages the application state and business logic for BitChat.
/// Acts as the primary coordinator between UI components and backend services,
/// implementing the BitchatDelegate protocol to handle network events.
@MainActor
final class ChatViewModel: ObservableObject, SynchronousMessageTransportEventDelegate, CommandContextProvider, GeohashParticipantContext, NostrInboundPipelineContext {
    // Use MessageFormattingEngine.Patterns for regex matching (shared, precompiled)
    typealias Patterns = MessageFormattingEngine.Patterns

    typealias GeoOutgoingContext = (channel: GeohashChannel, event: NostrEvent, identity: NostrIdentity, teleported: Bool)

    @MainActor
    var canSendMediaInCurrentContext: Bool {
        if let peer = selectedPrivateChatPeer {
            // Photos and voice notes work in 1:1 DMs (BLE Noise when nearby,
            // encrypted Blossom over Nostr when remote) and encrypted groups.
            return !(peer.isGeoDM || peer.isGeoChat)
        }
        switch activeChannel {
        case .mesh: return true
        case .location: return false
        }
    }

    var publicRateLimiter = MessageRateLimiter(
        senderCapacity: TransportConfig.uiSenderRateBucketCapacity,
        senderRefillPerSec: TransportConfig.uiSenderRateBucketRefillPerSec,
        contentCapacity: TransportConfig.uiContentRateBucketCapacity,
        contentRefillPerSec: TransportConfig.uiContentRateBucketRefillPerSec
    )

    /// Hides public spam on the mesh and geohash timelines. Under test each
    /// view model gets its own, so parallel tests don't share sender history.
    let spamFilter: SpamFilter = TestEnvironment.isRunningTests ? SpamFilter() : .shared

    // MARK: - Published Properties

    /// Read-only derived view of the ACTIVE public channel's conversation in
    /// the single-writer `ConversationStore`. SwiftUI renders through
    /// `PublicChatModel` (which observes the `Conversation` object directly);
    /// this view serves the coordinators/commands that need "the visible
    /// timeline" plus tests. Hot enough that the array is cached and
    /// invalidated from the store's `changes` subject (filtered to the
    /// active conversation) and on channel switches. `objectWillChange`
    /// fires on every store change via the sink in `init`.
    @MainActor
    var messages: [BitchatMessage] {
        if let cached = visibleMessagesCache { return cached }
        // Read-only lookup (never creates the conversation): this getter
        // runs during SwiftUI renders, where mutating the store's
        // `@Published` collections would publish mid-view-update.
        let current = conversations.conversationsByID[ConversationID(channelID: activeChannel)]?.messages ?? []
        visibleMessagesCache = current
        return current
    }
    private var visibleMessagesCache: [BitchatMessage]?
    var currentColorScheme: ColorScheme = .light
    var currentTheme: AppTheme = .matrix
    @Published private(set) var panicRecoveryBlocked = false
    var networkActivationAllowed: Bool { !panicRecoveryBlocked }
    @Published var nickname: String = "" {
        didSet {
            // Canonicalize whenever nickname is set: trim whitespace
            // (whitespace-only becomes ""), apply Unicode NFC so accented
            // names match regardless of how they were typed, and cap to
            // AnnouncementPacket's 255-byte UTF-8 TLV limit.
            let cleaned = (nickname.trimmedOrNilIfEmpty ?? "")
                .normalizedNickname
                .truncatedToUTF8Bytes(String.maxNicknameUTF8Bytes)
                .trimmedOrNilIfEmpty ?? ""
            if cleaned != nickname {
                nickname = cleaned
                return
            }
            // Update mesh service nickname if it's initialized
            if !isPanicResetting, !meshService.myPeerID.isEmpty {
                meshService.setNickname(nickname)
            }
        }
    }

    // MARK: - Service Delegates

    let commandProcessor: CommandProcessor
    let messageRouter: MessageRouter
    let privateChatManager: PrivateChatManager
    let unifiedPeerService: UnifiedPeerService
    let autocompleteService: AutocompleteService
    let deduplicationService: MessageDeduplicationService  // internal for test access
    lazy var outgoingCoordinator = ChatOutgoingCoordinator(context: self)
    private lazy var lifecycleCoordinator = ChatLifecycleCoordinator(context: self)
    private lazy var transportEventCoordinator = ChatTransportEventCoordinator(context: self)
    private lazy var peerListCoordinator = ChatPeerListCoordinator(context: self)
    lazy var messageFormatter = ChatMessageFormatter(viewModel: self)
    lazy var peerIdentityCoordinator = ChatPeerIdentityCoordinator(context: self)
    lazy var deliveryCoordinator = ChatDeliveryCoordinator(context: self)
    lazy var composerCoordinator = ChatComposerCoordinator(context: self)
    lazy var publicConversationCoordinator = ChatPublicConversationCoordinator(context: self)
    lazy var privateConversationCoordinator = ChatPrivateConversationCoordinator(context: self)
    lazy var nostrCoordinator = ChatNostrCoordinator(context: self)
    lazy var mediaTransferCoordinator = ChatMediaTransferCoordinator(context: self)
    lazy var liveVoiceCoordinator = ChatLiveVoiceCoordinator(
        context: self,
        sweepsOnInit: !TestEnvironment.isRunningTests,
        asyncStartupSweep: true
    )
    lazy var verificationCoordinator = ChatVerificationCoordinator(context: self)
    lazy var groupCoordinator = ChatGroupCoordinator(context: self)
    lazy var vouchCoordinator = ChatVouchCoordinator(context: self)

    // Computed properties for compatibility
    @MainActor
    var connectedPeers: Set<PeerID> { unifiedPeerService.connectedPeerIDs }
    /// Monotonic counter incremented only when `allPeers`'s peer-ID membership
    /// changes, allowing `ChatMessageFormatter` to skip O(N) mesh palette
    /// seed rebuilds on every row lookup.
    private(set) var meshPeerMembershipRevision: UInt64 = 0
    /// Monotonic counter incremented when either peer-ID membership OR any
    /// peer's display nickname changes, so sender-name lookup indexes stay fresh.
    private(set) var meshPeerDisplayNameRevision: UInt64 = 0
    @Published var allPeers: [BitchatPeer] = [] {
        didSet {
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
    @Published var activePublicVoiceTalker: String?
    /// Peer currently talking live in a direct message, nil when nobody.
    @Published var activeDirectVoiceTalker: LiveVoiceTalker?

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

    var peerIndex: [PeerID: BitchatPeer] = [:]

    // MARK: - Autocomplete Properties

    @Published var autocompleteSuggestions: [String] = []
    @Published var showAutocomplete: Bool = false
    var autocompleteRange: NSRange? = nil
    @Published var selectedAutocompleteIndex: Int = 0

    // MARK: - Services and Storage

    let meshService: Transport
    let idBridge: NostrIdentityBridge
    let identityManager: SecureIdentityStateManagerProtocol
    /// Single source of truth for conversation message state and selection
    /// (docs/CONVERSATION-STORE-DESIGN.md). Owned by `AppRuntime` and passed
    /// through.
    let conversations: ConversationStore
    let peerIdentityStore: PeerIdentityStore
    let locationPresenceStore: LocationPresenceStore
    let locationManager: LocationChannelManager

    var nostrRelayManager: NostrRelayManager?
    var geohashNostrTransportStorage: NostrTransport?
    let userDefaults: UserDefaults
    let keychain: KeychainManagerProtocol
    let panicRecoveryOperations: PanicRecoveryOperations
    let panicNetworkLifecycle: PanicNetworkLifecycle
    var isPanicResetting = false
    /// Private group membership: keys in the keychain, metadata on disk.
    let groupStore: GroupStore
    let groupOutboxStore: GroupOutboxStore?
    let nostrPeerRouteStore: NostrPeerRouteStore
    /// Encrypted local persistence for private DMs and group chats, plus
    /// per-chat disappearing message timers.
    let encryptedHistoryStore: EncryptedHistoryStore
    var historyPersistTask: Task<Void, Never>?
    var expirationSweepTask: Task<Void, Never>?
    let nicknameKey = "bitchat.nickname"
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
    private(set) var geoSubscriptionID: String? = nil
    private(set) var geoDmSubscriptionID: String? = nil
    var currentGeohash: String? {
        get { locationPresenceStore.currentGeohash }
        set { locationPresenceStore.setCurrentGeohash(newValue) }
    }
    var cachedGeohashIdentity: (geohash: String, identity: NostrIdentity)? = nil // Cache current geohash identity
    var geoNicknames: [String: String] {
        get { locationPresenceStore.geoNicknames }
        set { locationPresenceStore.replaceGeoNicknames(newValue) }
    } // pubkeyHex(lowercased) -> nickname
    // Show Tor status once per app launch
    var torStatusAnnounced = false
    // Track whether a Tor restart is pending so we only announce
    // "tor restarted" after an actual restart, not the first launch.
    var torRestartPending: Bool = false
    // Announce a stalled bootstrap once per attempt, not once per poll.
    var torStallAnnounced: Bool = false
    // Live "tor is blocked" state for the connectivity banner. The system
    // message above only reaches geohash timelines; this is the chrome-level
    // signal that stays up until tor actually gets through.
    @Published var torBlocked: Bool = false
    var geoChannelCoordinator: GeoChannelCoordinator?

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
    @Published var showBluetoothAlert = false
    @Published var bluetoothAlertMessage = ""
    @Published var bluetoothState: CBManagerState = .unknown
    @Published private(set) var legacyPrivateMediaConsentRequest: LegacyPrivateMediaConsentRequest?
    @MainActor var queuedPrivateChatClears: [
        PendingPrivateChatClear
    ] = []
    @MainActor var privateChatClearInFlight = false
    @MainActor var privateChatClearGeneration: UInt64 = 0
    private var pendingLegacyPrivateMediaConsents: [PendingLegacyPrivateMediaConsent] = []

    private func performDeliveryUpdate(_ update: @escaping @MainActor (ChatDeliveryCoordinator) -> Void) {
        update(deliveryCoordinator)
    }
    // Geohash participant tracker
    let participantTracker = GeohashParticipantTracker(activityCutoff: -TransportConfig.uiRecentCutoffFiveMinutesSeconds)
    // Participants who indicated they teleported (by tag in their events)
    var teleportedGeo: Set<String> {
        get { locationPresenceStore.teleportedGeo }
        set { locationPresenceStore.replaceTeleportedGeo(newValue) }
    }  // lowercased pubkey hex
    // Sampling subscriptions for multiple geohashes (when channel sheet is open)
    // Single-writer: mutate only via `addGeoSamplingSub` / `removeGeoSamplingSub` / `clearGeoSamplingSubs` below.
    private(set) var geoSamplingSubs: [String: String] = [:] // subID -> geohash
    var lastGeoNotificationAt: [String: Date] = [:] // geohash -> last notify time

    // MARK: - Message Delivery Tracking

    var cancellables = Set<AnyCancellable>()

    var transferIdToMessageIDs: [String: [String]] {
        mediaTransferCoordinator.transferIdToMessageIDs
    }

    var messageIDToTransferId: [String: String] {
        mediaTransferCoordinator.messageIDToTransferId
    }

    // MARK: - Public message batching (UI perf)
    let publicMessagePipeline: PublicMessagePipeline

    // Backing store for `sentReadReceipts` persistence. `.standard` in
    // production; injectable so tests can use a scratch suite that does not
    // leak state between runs.
    let readReceiptsDefaults: UserDefaults

    /// Default read-receipt persistence store. Production uses `.standard`.
    /// Under test, every instance gets its own scratch suite: a per-process
    /// shared suite let one test's persisted receipts leak into another
    /// test's freshly constructed view model (surfaced as an order-dependent
    /// CI flake on a duplicated message ID), and tests never pollute
    /// `.standard`.
    static func defaultReadReceiptsDefaults() -> UserDefaults {
        guard TestEnvironment.isRunningTests else { return .standard }
        let suiteName = "chat.bitchat.tests.readReceipts.\(UUID().uuidString)"
        guard let scratch = UserDefaults(suiteName: suiteName) else { return .standard }
        scratch.removePersistentDomain(forName: suiteName)
        return scratch
    }

    // Track sent read receipts to avoid duplicates. Persisted exclusively inside
    // `EncryptedHistoryStore` (sealed with the Keychain history key and gated on
    // `PrivacyModeSettings.persistPrivateHistory`) so Stealth / RAM-only mode and
    // ephemeral chats never write message IDs to plaintext `UserDefaults`.
    var isRestoringPersistedHistory = false

    var sentReadReceipts: Set<String> = [] {  // messageID set
        didSet {
            guard !isRestoringPersistedHistory, oldValue != sentReadReceipts else { return }
            schedulePersistPrivateHistory()
        }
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

    // Track which GeoDM messages we've already sent a delivery ACK for (by messageID)
    // Single-writer: mutate only via `markGeoDeliveryAckSent(_:)` below.
    private(set) var sentGeoDeliveryAcks: Set<String> = []

    // Track app startup phase to prevent marking old messages as unread
    var isStartupPhase = true

    // ConversationStore field audit bookkeeping (see auditConversationStore()):
    // runs on the read-receipt cleanup cadence, heartbeat sampled first +
    // every `TransportConfig.conversationStoreAuditLogInterval`th audit.
    private var storeAuditCount = 0
    private var storeAuditLastAppendCount = 0
    private var storeAuditLastTotalMessageCount = -1
    private var storeAuditLastConversationCount = -1
    // Announce Tor initial readiness once per launch to avoid duplicates
    var torInitialReadyAnnounced: Bool = false

    // Track Nostr pubkey mappings for unknown senders
    // Single-writer: mutate only via `registerNostrKeyMapping` / `removeNostrKeyMappings` below.
    private(set) var nostrKeyMapping: [PeerID: String] = [:]  // senderPeerID -> nostrPubkey

    // Track originating geohash per GeoDM conversation so replies and read
    // receipts sign with the thread's own per-geohash identity even if the user
    // has switched to `.mesh` or a different location channel.
    private(set) var geoDMGeohashByPeerID: [PeerID: String] = [:]

    // MARK: - Single-Writer Intent Operations
    // Owner-side mutation paths for state the coordinator contexts may read
    // but not write directly. Each op is the sole way to mutate its backing
    // state, so check-then-mutate races between coordinators cannot occur.

    /// Records the Nostr pubkey behind a (possibly virtual) peer ID.
    @MainActor
    func registerNostrKeyMapping(_ pubkey: String, for peerID: PeerID) {
        nostrKeyMapping[peerID] = pubkey
        if peerID.isGeoDM,
           geoDMGeohashByPeerID[peerID] == nil,
           NostrPeerInteropStore.shared.mode(forPubkeyHex: pubkey) == .standardNIP17Plaintext {
            syncDirectNostrRoutes()
        }
    }

    /// Binds a GeoDM conversation key to the geohash whose derived identity owns it.
    @MainActor
    func registerGeoDMGeohash(_ geohash: String, for peerID: PeerID) {
        guard peerID.isGeoDM, !geohash.isEmpty else { return }
        geoDMGeohashByPeerID[peerID] = geohash
        if let pubkey = nostrKeyMapping[peerID],
           NostrPeerInteropStore.shared.mode(forPubkeyHex: pubkey) == .standardNIP17Plaintext {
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
    func clearNostrKeyMappingsForPanic() {
        nostrKeyMapping.removeAll()
        geoDMGeohashByPeerID.removeAll()
    }

    @MainActor
    func clearGeoDeliveryAcksForPanic() {
        sentGeoDeliveryAcks.removeAll(keepingCapacity: false)
    }

    @MainActor
    func setPanicRecoveryBlocked(_ blocked: Bool) {
        panicRecoveryBlocked = blocked
    }

    /// Drops every key mapping that resolves to the given (lowercased) Nostr pubkey.
    @MainActor
    func removeNostrKeyMappings(matchingPubkeyHexLowercased hex: String) {
        for (key, value) in nostrKeyMapping where value.lowercased() == hex {
            nostrKeyMapping.removeValue(forKey: key)
            geoDMGeohashByPeerID.removeValue(forKey: key)
        }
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
        sentReadReceipts.insert(messageID).inserted
    }

    /// Records that a GeoDM delivery ACK is being sent for `messageID`.
    /// Returns `false` when one was already recorded — the caller must skip sending.
    @MainActor
    @discardableResult
    func markGeoDeliveryAckSent(_ messageID: String) -> Bool {
        sentGeoDeliveryAcks.insert(messageID).inserted
    }

    /// Forgets that read receipts were sent for `ids` so READ acks can be
    /// re-sent after the peer reconnects.
    @MainActor
    func unmarkReadReceiptsSent(_ ids: [String]) {
        sentReadReceipts.subtract(ids)
    }

    /// Drops every recorded read receipt whose message ID is no longer valid.
    /// Returns the number of receipts removed.
    @MainActor
    func pruneSentReadReceipts(keeping validMessageIDs: Set<String>) -> Int {
        guard !sentReadReceipts.isEmpty else { return 0 }
        let kept = sentReadReceipts.intersection(validMessageIDs)
        let removed = sentReadReceipts.count - kept.count
        if removed > 0 {
            sentReadReceipts = kept
        }
        return removed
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

    /// Queues a system message for the next geohash channel visit. (Tiny
    /// UI-flow queue formerly on `PublicTimelineStore`; it is notice text,
    /// not conversation state, so it stays on the owner.)
    @MainActor
    func queueGeohashSystemMessage(_ content: String) {
        pendingGeohashSystemMessages.append(content)
    }

    /// Drains the queued geohash system messages (single consumer:
    /// `GeohashSubscriptionManager.switchLocationChannel`).
    @MainActor
    func drainPendingGeohashSystemMessages() -> [String] {
        defer { pendingGeohashSystemMessages.removeAll(keepingCapacity: false) }
        return pendingGeohashSystemMessages
    }

    @MainActor
    func clearPendingGeohashSystemMessages() {
        pendingGeohashSystemMessages.removeAll()
    }

    // Single-writer: mutate only via `queueGeohashSystemMessage(_:)`,
    // `drainPendingGeohashSystemMessages()`, and `clearPendingGeohashSystemMessages()`.
    private var pendingGeohashSystemMessages: [String] = []

    // MARK: - Initialization

    @MainActor
    convenience init(
        keychain: KeychainManagerProtocol,
        idBridge: NostrIdentityBridge,
        identityManager: SecureIdentityStateManagerProtocol,
        conversations: ConversationStore? = nil,
        peerIdentityStore: PeerIdentityStore? = nil,
        locationPresenceStore: LocationPresenceStore? = nil,
        locationManager: LocationChannelManager = .shared
    ) {
        let livePanicRecoveryOperations = PanicRecoveryOperations.live()
        let startSuspendedForRecovery: Bool
        do {
            startSuspendedForRecovery =
                try livePanicRecoveryOperations.isPending()
        } catch {
            startSuspendedForRecovery = true
        }
        // Preserve the preflight decision used to defer CoreBluetooth. A
        // transiently successful second read must not skip recovery and leave
        // the service permanently suspended without running the wipe.
        let panicRecoveryOperations = PanicRecoveryOperations(
            isPending: {
                if startSuspendedForRecovery {
                    return true
                }
                return try livePanicRecoveryOperations.isPending()
            },
            begin: livePanicRecoveryOperations.begin,
            wipeMedia: livePanicRecoveryOperations.wipeMedia,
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
            outboxStore: MessageOutboxStore(keychain: keychain),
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
        userDefaults: UserDefaults = .standard,
        readReceiptsDefaults: UserDefaults? = nil,
        outboxStore: MessageOutboxStore? = nil,
        encryptedHistoryStore: EncryptedHistoryStore? = nil,
        panicMediaWipe: (() throws -> Void)? = nil,
        panicRecoveryOperations: PanicRecoveryOperations? = nil,
        panicNetworkLifecycle: PanicNetworkLifecycle = .noop
    ) {
        let conversations = conversations ?? ConversationStore()
        let peerIdentityStore = peerIdentityStore ?? PeerIdentityStore()
        let locationPresenceStore = locationPresenceStore ?? LocationPresenceStore()
        let services = ChatViewModelServiceBundle(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            meshService: transport,
            outboxStore: outboxStore
        )

        self.keychain = keychain
        self.userDefaults = userDefaults
        self.panicRecoveryOperations = panicRecoveryOperations
            ?? .ephemeral(wipeMedia: panicMediaWipe ?? {})
        self.panicNetworkLifecycle = panicNetworkLifecycle
        self.groupStore = GroupStore(
            keychain: keychain,
            loadSynchronously: TestEnvironment.isRunningTests
        )
        self.groupOutboxStore = GroupOutboxStore(
            keychain: keychain,
            persistsToDisk: !TestEnvironment.isRunningTests
        )
        self.nostrPeerRouteStore = NostrPeerRouteStore(
            keychain: keychain,
            persistsToDisk: !TestEnvironment.isRunningTests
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
            }
        )
        self.idBridge = idBridge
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
        let readReceiptsDefaults = readReceiptsDefaults ?? Self.defaultReadReceiptsDefaults()
        self.readReceiptsDefaults = readReceiptsDefaults
        self.sentReadReceipts = ChatViewModelBootstrapper.loadPersistedReadReceipts(userDefaults: readReceiptsDefaults)

        // Republish on every store change so SwiftUI observers of the
        // view model refresh. This replaces the UI-update role of the old
        // `PrivateChatManager.@Published` dictionaries and the old
        // `@Published var messages`. Changes touching the ACTIVE public
        // conversation also invalidate the derived `messages` cache before
        // observers re-read it.
        conversations.changes
            .sink { [weak self] change in
                guard let self else { return }
                if self.changeAffectsActivePublicConversation(change) {
                    self.visibleMessagesCache = nil
                }
                if !self.isRestoringPersistedHistory && self.changeAffectsDirectConversation(change) {
                    self.pruneExpiredIfIncomingDirectChange(change)
                    self.scheduleNextExpirationSweep()
                    self.schedulePersistPrivateHistory()
                }
            }
            .store(in: &cancellables)

        let recoveryRequired: Bool
        do {
            recoveryRequired = try self.panicRecoveryOperations.isPending()
        } catch {
            // Failure to read the latch cannot fail open. Re-run the complete
            // transaction; a persistent storage failure leaves services
            // blocked below.
            recoveryRequired = true
            SecureLogger.error(
                "Could not read panic-recovery state; retrying the full wipe before startup: \(error)",
                category: .security
            )
        }

        if recoveryRequired {
            SecureLogger.warning(
                "Pending panic recovery detected; wiping before runtime services start",
                category: .security
            )
            _ = panicClearAllData(restartServices: false)
        }

        // Eagerly initialize coordinators before transports attach so non-main
        // BitchatDelegate callers (e.g. test transports like MockTransport or
        // any future off-main delegate delivery) cannot race Swift lazy var init.
        _ = transportEventCoordinator
        _ = peerListCoordinator

        if networkActivationAllowed {
            restorePersistedPrivateHistoryIfEnabled()
            ChatViewModelBootstrapper(viewModel: self).configure()
        }
    }

    // MARK: - Nickname Management

    func loadNickname() {
        if let savedNickname = userDefaults.string(forKey: nicknameKey) {
            nickname = savedNickname.trimmed
        } else {
            nickname = "anon\(Int.random(in: 1000...9999))"
            saveNickname()
        }
    }

    func saveNickname() {
        userDefaults.set(nickname, forKey: nicknameKey)
        // Persist nickname; no need to force synchronize

        // Send announce with new nickname to all peers
        meshService.sendBroadcastAnnounce()
    }

    func validateAndSaveNickname() {
        nickname = nickname.trimmedOrNilIfEmpty ?? "anon\(Int.random(in: 1000...9999))"
        saveNickname()
    }

    // MARK: - Blocked Users Management (Delegated to PeerStateManager)

    /// Check if a peer has unread messages, including messages stored under stable Noise keys and temporary Nostr peer IDs
    @MainActor
    func hasUnreadMessages(for peerID: PeerID, unreadPeerIDs: Set<PeerID>? = nil) -> Bool {
        peerIdentityCoordinator.hasUnreadMessages(for: peerID, unreadPrivateMessages: unreadPeerIDs)
    }

    // MARK: - Public Key and Identity Management

    @MainActor
    func isPeerBlocked(_ peerID: PeerID) -> Bool {
        peerIdentityCoordinator.isPeerBlocked(peerID)
    }

    // Helper method to update selectedPrivateChatPeer if fingerprint matches
    @MainActor
    func updatePrivateChatPeerIfNeeded() {
        peerIdentityCoordinator.updatePrivateChatPeerIfNeeded()
    }

    // MARK: - Message Sending

    /// Sends a message through the BitChat network.
    /// - Parameter content: The message content to send
    /// - Note: Automatically handles command processing if content starts with '/'
    ///         Routes to private chat if one is selected, otherwise broadcasts
    @MainActor
    func sendMessage(_ content: String) {
        outgoingCoordinator.sendMessage(content)
    }

    /// Sends a 👋 to the mesh channel regardless of the active channel.
    @MainActor
    func sendMeshWave() {
        outgoingCoordinator.sendMeshWave()
    }

    // MARK: - Geohash Participants

    @MainActor
    func isSelfSender(peerID: PeerID?, displayName: String?) -> Bool {
        guard let peerID else { return false }
        if peerID == meshService.myPeerID { return true }
        guard peerID.isGeoDM || peerID.isGeoChat else { return false }
        guard let gh = currentGeohash,
              let myIdentity = geohashIdentity(for: gh) else { return false }

        let myPubkeyHex = myIdentity.publicKeyHex.lowercased()
        if let mapped = nostrKeyMapping[peerID]?.lowercased(), mapped == myPubkeyHex {
            return true
        }
        if peerID == PeerID(nostr: myIdentity.publicKeyHex) {
            return true
        }
        let suffix = myIdentity.publicKeyHex.suffix(4)
        let expected = (nickname + "#" + suffix).lowercased()
        if let display = displayName?.lowercased(), display == expected {
            return true
        }

        return false
    }

    /// This device's identity in `geohash`'s location channel, through the
    /// `cachedGeohashIdentity` slot the message formatter shares (cleared on
    /// panic), so per-row callers pay no derivation.
    @MainActor
    func geohashIdentity(for geohash: String) -> NostrIdentity? {
        if let cached = cachedGeohashIdentity, cached.geohash == geohash {
            return cached.identity
        }
        guard let identity = try? idBridge.deriveIdentity(forGeohash: geohash) else { return nil }
        cachedGeohashIdentity = (geohash, identity)
        return identity
    }

    // MARK: - Public helpers

    /// Return the current, pruned, sorted people list for the active geohash without mutating state.
    @MainActor
    func visibleGeohashPeople() -> [GeoPerson] {
        publicConversationCoordinator.visibleGeohashPeople()
    }

    /// CommandContextProvider conformance - returns visible geo participants
    func getVisibleGeoParticipants() -> [CommandGeoParticipant] {
        publicConversationCoordinator.getVisibleGeoParticipants()
    }
    /// Returns the current participant count for a specific geohash, using the 5-minute activity window.
    @MainActor
    func geohashParticipantCount(for geohash: String) -> Int {
        publicConversationCoordinator.geohashParticipantCount(for: geohash)
    }

    // MARK: - GeohashParticipantContext Protocol

    func displayNameForPubkey(_ pubkeyHex: String) -> String {
        publicConversationCoordinator.displayNameForPubkey(pubkeyHex)
    }

    func isBlocked(_ pubkeyHexLowercased: String) -> Bool {
        publicConversationCoordinator.isBlocked(pubkeyHexLowercased)
    }

    // Geohash block helpers
    @MainActor
    func isGeohashUserBlocked(pubkeyHexLowercased: String) -> Bool {
        publicConversationCoordinator.isGeohashUserBlocked(pubkeyHexLowercased: pubkeyHexLowercased)
    }
    @MainActor
    func blockGeohashUser(
        pubkeyHexLowercased: String,
        displayName: String,
        target: ConversationTarget? = nil
    ) {
        publicConversationCoordinator.blockGeohashUser(
            pubkeyHexLowercased: pubkeyHexLowercased,
            displayName: displayName,
            target: target
        )
    }
    @MainActor
    func unblockGeohashUser(
        pubkeyHexLowercased: String,
        displayName: String,
        target: ConversationTarget? = nil
    ) {
        publicConversationCoordinator.unblockGeohashUser(
            pubkeyHexLowercased: pubkeyHexLowercased,
            displayName: displayName,
            target: target
        )
    }

    // Mesh (Noise identity) block helpers. Unlike the `/block <nickname>`
    // command, these resolve and persist the block by the peer's stable
    // fingerprint (derived from `peerID`), so the exact tapped peer is
    // (un)blocked — unambiguous across nickname collisions and functional for
    // offline peers that can no longer be resolved through the mesh service.
    @MainActor
    func blockMeshPeer(peerID: PeerID, displayName: String) {
        setMeshPeerBlocked(peerID, blocked: true, displayName: displayName)
    }

    @MainActor
    func unblockMeshPeer(peerID: PeerID, displayName: String) {
        setMeshPeerBlocked(peerID, blocked: false, displayName: displayName)
    }

    @MainActor
    private func setMeshPeerBlocked(_ peerID: PeerID, blocked: Bool, displayName: String) {
        guard let fingerprint = unifiedPeerService.setBlocked(peerID, blocked: blocked) else {
            addCommandOutput(
                String(
                    format: String(
                        localized: blocked ? "system.mesh.block_failed" : "system.mesh.unblock_failed",
                        comment: "System message shown when a mesh peer cannot be blocked or unblocked"
                    ),
                    locale: .current,
                    displayName
                )
            )
            return
        }
        if blocked {
            nostrPeerRouteStore.removeRoute(forFingerprint: fingerprint)
        }
        syncDirectNostrRoutes()
        addCommandOutput(
            String(
                format: String(
                    localized: blocked ? "system.mesh.blocked" : "system.mesh.unblocked",
                    comment: "System message shown when a mesh peer is blocked or unblocked"
                ),
                locale: .current,
                displayName
            )
        )
    }

    func displayNameForNostrPubkey(_ pubkeyHex: String) -> String {
        publicConversationCoordinator.displayNameForNostrPubkey(pubkeyHex)
    }

    @MainActor
    func nicknameForPeer(_ peerID: PeerID) -> String {
        peerIdentityCoordinator.nicknameForPeer(peerID)
    }

    @MainActor
    func removeMessage(withID messageID: String, cleanupFile: Bool = false) {
        publicConversationCoordinator.removeMessage(withID: messageID, cleanupFile: cleanupFile)
    }

    /// Add a local system message to a private chat (no network send)
    @MainActor
    func addLocalPrivateSystemMessage(_ content: String, to peerID: PeerID) {
        let systemMessage = BitchatMessage(
            sender: "system",
            content: content,
            timestamp: Date(),
            isRelay: false,
            originalSender: nil,
            isPrivate: true,
            recipientNickname: meshService.peerNickname(peerID: peerID),
            senderPeerID: meshService.myPeerID
        )
        appendPrivateMessage(systemMessage, to: peerID)
    }

    // MARK: - Bluetooth State Management

    /// Updates the Bluetooth state and shows appropriate alerts
    /// - Parameter state: The current Bluetooth manager state
    @MainActor
    func updateBluetoothState(_ state: CBManagerState) {
        bluetoothState = state
        let alertUpdate = ChatBluetoothAlertPolicy.update(for: state)
        showBluetoothAlert = alertUpdate.isPresented
        if let message = alertUpdate.message {
            bluetoothAlertMessage = message
        }
    }

    // MARK: - Private Chat Management

    /// Initiates a private chat session with a peer.
    /// - Parameter peerID: The peer's ID to start chatting with
    /// - Note: Switches the UI to private chat mode and loads message history
    @MainActor
    func startPrivateChat(with peerID: PeerID) {
        peerIdentityCoordinator.startPrivateChat(with: peerID)
    }

    @MainActor
    func endPrivateChat() {
        peerIdentityCoordinator.endPrivateChat()
    }

    @MainActor
    @objc func handlePeerStatusUpdate(_: Notification) {
        peerIdentityCoordinator.handlePeerStatusUpdate()
    }

    @objc func handleFavoriteStatusChanged(_ notification: Notification) {
        peerIdentityCoordinator.handleFavoriteStatusChanged(notification)
        groupCoordinator.refreshMemberNostrRoutingFromFavorites()
        syncDirectNostrRoutes()
    }

    /// Rebuilds supplemental 1:1 Nostr DM routes from mutual-DM key exchanges
    /// (`nostrPeerRouteStore`) and shared encrypted private groups (`groupStore`),
    /// pushing them to `NostrTransport` and keeping default Nostr relay
    /// activation alive when any hybrid route exists.
    func syncDirectNostrRoutes() {
        var routes: [PeerID: String] = [:]
        let myFingerprint = myNoiseFingerprint()

        // 1. Learned mutual-DM Nostr routes (cryptographically bound over Noise).
        for (noiseKey, route) in nostrPeerRouteStore.routes {
            let fingerprint = noiseKey.sha256Fingerprint()
            guard !identityManager.isBlocked(fingerprint: fingerprint),
                  !identityManager.isNostrBlocked(pubkeyHexLowercased: route.nostrPubkeyHex) else { continue }
            routes[PeerID(hexData: noiseKey)] = route.nostrPubkeyHex
            routes[PeerID(publicKey: noiseKey)] = route.nostrPubkeyHex
        }

        // 2. Shared encrypted private-group members with known Nostr pubkeys.
        for group in groupStore.groups {
            for member in group.members where member.fingerprint != myFingerprint {
                guard !identityManager.isBlocked(fingerprint: member.fingerprint),
                      let pubkeyHex = FavoritesPersistenceService.nostrPubkeyHex(from: member.nostrPubkeyHex),
                      !identityManager.isNostrBlocked(pubkeyHexLowercased: pubkeyHex) else { continue }
                let shortID = PeerID(str: String(member.fingerprint.prefix(16)))
                if routes[shortID] == nil {
                    routes[shortID] = pubkeyHex
                }
                if let identity = identityManager.getCryptoIdentitiesByPeerIDPrefix(shortID)
                    .first(where: { $0.fingerprint == member.fingerprint }) {
                    let fullID = PeerID(hexData: identity.publicKey)
                    if routes[fullID] == nil {
                        routes[fullID] = pubkeyHex
                    }
                }
            }
        }

        // 3. External NIP-17 account DM peers without a Noise identity or geohash.
        for (peerID, rawPubkey) in nostrKeyMapping where peerID.isGeoDM && geoDMGeohashByPeerID[peerID] == nil {
            guard let pubkeyHex = FavoritesPersistenceService.nostrPubkeyHex(from: rawPubkey),
                  !identityManager.isNostrBlocked(pubkeyHexLowercased: pubkeyHex),
                  NostrPeerInteropStore.shared.mode(forPubkeyHex: pubkeyHex) == .standardNIP17Plaintext else {
                continue
            }
            if routes[peerID] == nil {
                routes[peerID] = pubkeyHex
            }
        }

        messageRouter.nostrTransport?.updateAdditionalNostrRoutes(routes)
        let hasHybridNostr = groupStore.hasActiveMultiMemberGroup || !routes.isEmpty
        if networkActivationAllowed && !TestEnvironment.isRunningTests {
            NetworkActivationService.shared.setHasNostrGroups(hasHybridNostr)
            if hasHybridNostr && NetworkActivationService.shared.activationAllowed {
                ensureNostrMessageHandlingSubscribed()
            }
        }
    }

    /// Precomputes the set of 16-hex short peer IDs reachable via shared
    /// encrypted groups so list rebuilds don't scan every group on every row.
    func groupNostrShortPeerIDs() -> Set<String> {
        let myFingerprint = myNoiseFingerprint()
        var shortIDs: Set<String> = []
        for group in groupStore.groups {
            for member in group.members {
                guard member.fingerprint != myFingerprint,
                      FavoritesPersistenceService.nostrPubkeyHex(from: member.nostrPubkeyHex) != nil else {
                    continue
                }
                shortIDs.insert(String(member.fingerprint.prefix(16)))
            }
        }
        return shortIDs
    }

    /// True when `peerID` has a known 1:1 Nostr route via mutual favorite,
    /// mutual-DM Noise exchange, or shared encrypted group membership.
    func hasDirectNostrRoute(for peerID: PeerID, precomputedGroupShortIDs: Set<String>? = nil) -> Bool {
        if let nostr = messageRouter.nostrTransport, nostr.isPeerReachable(peerID) {
            return true
        }
        if nostrPeerRouteStore.nostrPubkeyHex(forPeerID: peerID) != nil {
            return true
        }
        let short = peerID.toShort()
        if let precomputedGroupShortIDs {
            return precomputedGroupShortIDs.contains(short.id)
        }
        let myFingerprint = myNoiseFingerprint()
        for group in groupStore.groups {
            if group.members.contains(where: {
                $0.fingerprint != myFingerprint
                    && String($0.fingerprint.prefix(16)) == short.id
                    && FavoritesPersistenceService.nostrPubkeyHex(from: $0.nostrPubkeyHex) != nil
            }) {
                return true
            }
        }
        return false
    }

    // MARK: - App Lifecycle

    /// Tracks whether the app is currently active in the foreground so an open
    /// DM does not emit read receipts or suppress alerts while backgrounded or
    /// locked. Defaults to `true` for headless tests and foreground launch.
    private(set) var isAppActive: Bool = true

    @MainActor
    func setAppActive(_ active: Bool) {
        isAppActive = active
    }

    @MainActor
    func handleDidBecomeActive() {
        isAppActive = true
        lifecycleCoordinator.handleDidBecomeActive()
    }

    @MainActor
    func handleScreenshotCaptured() {
        lifecycleCoordinator.handleScreenshotCaptured()
    }

    /// Save identity state without stopping services (for backgrounding)
    func saveIdentityState() {
        flushPersistedReadReceiptsSynchronously()
        lifecycleCoordinator.saveIdentityState()
    }

    @objc func applicationWillTerminate() {
        flushPersistedReadReceiptsSynchronously()
        lifecycleCoordinator.applicationWillTerminate()
    }

    @MainActor
    func markPrivateMessagesAsRead(from peerID: PeerID) {
        lifecycleCoordinator.markPrivateMessagesAsRead(from: peerID)
    }

    @MainActor
    func getPeerIDForNickname(_ nickname: String) -> PeerID? {
        peerIdentityCoordinator.getPeerIDForNickname(nickname)
    }

    // MARK: - Autocomplete

    func updateAutocomplete(for text: String, cursorPosition: Int) {
        composerCoordinator.updateAutocomplete(for: text, cursorPosition: cursorPosition)
    }

    func completeNickname(_ nickname: String, in text: inout String) -> Int {
        composerCoordinator.completeNickname(nickname, in: &text)
    }

    // MARK: - Message Formatting

    @MainActor
    func formatMessageAsText(_ message: BitchatMessage, colorScheme: ColorScheme, theme: AppTheme? = nil) -> AttributedString {
        messageFormatter.formatMessageAsText(message, colorScheme: colorScheme, theme: theme ?? currentTheme)
    }

    @MainActor
    func formatMessageHeader(_ message: BitchatMessage, colorScheme: ColorScheme, theme: AppTheme? = nil) -> AttributedString {
        messageFormatter.formatMessageHeader(message, colorScheme: colorScheme, theme: theme ?? currentTheme)
    }

    @MainActor
    func formatMessageBody(_ message: BitchatMessage, colorScheme: ColorScheme, theme: AppTheme? = nil) -> AttributedString {
        messageFormatter.formatMessageBody(message, colorScheme: colorScheme, theme: theme ?? currentTheme)
    }

    @MainActor
    func formatModernSenderName(_ message: BitchatMessage, colorScheme: ColorScheme, theme: AppTheme? = nil) -> AttributedString {
        messageFormatter.formatModernSenderName(message, colorScheme: colorScheme, theme: theme ?? currentTheme)
    }

    // MARK: - Noise Protocol Support

    @MainActor
    func updateEncryptionStatusForPeers() {
        peerIdentityCoordinator.updateEncryptionStatusForPeers()
    }

    @MainActor
    func updateEncryptionStatus(for peerID: PeerID) {
        peerIdentityCoordinator.updateEncryptionStatus(for: peerID)
    }

    @MainActor
    func getEncryptionStatus(for peerID: PeerID) -> EncryptionStatus {
        peerIdentityCoordinator.getEncryptionStatus(for: peerID)
    }

    // Clear caches when data changes
    @MainActor
    func invalidateEncryptionCache(for peerID: PeerID? = nil) {
        peerIdentityCoordinator.invalidateEncryptionCache(for: peerID)
    }

    // MARK: - Message Handling

    /// Invalidates the derived `messages` cache and notifies observers.
    /// (Formerly pulled the channel's timeline into a stored `messages`
    /// array; `messages` is now derived from the `ConversationStore`, so
    /// only the invalidation remains. The `channel` parameter is kept for
    /// call-site compatibility — every caller passes the active channel.)
    @MainActor
    func refreshVisibleMessages(from channel: ChannelID? = nil) {
        visibleMessagesCache = nil
    }

    /// `true` when a store change touches the active public conversation
    /// (so the derived `messages` cache must be invalidated).
    @MainActor
    private func changeAffectsActivePublicConversation(_ change: ConversationChange) -> Bool {
        let activeID = ConversationID(channelID: activeChannel)
        switch change {
        case .appended(let id, _),
             .updated(let id, _),
             .statusChanged(let id, _, _),
             .messageRemoved(let id, _),
             .cleared(let id),
             .removed(let id),
             .unreadChanged(let id, _):
            return id == activeID
        case .migrated(let source, let destination):
            return source == activeID || destination == activeID
        }
    }

    // Public helpers for views to color peers consistently in lists
    @MainActor
    func colorForNostrPubkey(_ pubkeyHexLowercased: String, isDark: Bool) -> Color {
        messageFormatter.colorForNostrPubkey(pubkeyHexLowercased, isDark: isDark)
    }

    @MainActor
    func colorForMeshPeer(id peerID: PeerID, isDark: Bool) -> Color {
        messageFormatter.colorForMeshPeer(id: peerID, isDark: isDark)
    }

    @MainActor
    func colorForPeer(id peerID: PeerID, isDark: Bool) -> Color {
        messageFormatter.colorForPeer(id: peerID, isDark: isDark)
    }

    @MainActor
    func colorForSenderName(_ senderName: String, isDark: Bool) -> Color {
        messageFormatter.colorForSenderName(senderName, isDark: isDark)
    }

    // Clear the current public channel's timeline (visible + persistent buffer)
    @MainActor
    func clearCurrentPublicTimeline() {
        publicConversationCoordinator.clearCurrentPublicTimeline()
    }

    // MARK: - Peer Lookup Helpers

    func getPeer(byID peerID: PeerID) -> BitchatPeer? {
        return peerIndex[peerID]
    }

    @MainActor
    func getFingerprint(for peerID: PeerID) -> String? {
        peerIdentityCoordinator.getFingerprint(for: peerID)
    }

    /// Helper to resolve nickname for a peer ID through various sources
    @MainActor
    func resolveNickname(for peerID: PeerID) -> String {
        peerIdentityCoordinator.resolveNickname(for: peerID)
    }

    @MainActor
    func getMyFingerprint() -> String {
        peerIdentityCoordinator.getMyFingerprint()
    }

    @MainActor
    func verifyFingerprint(for peerID: PeerID) {
        verificationCoordinator.verifyFingerprint(for: peerID)
    }

    @MainActor
    func unverifyFingerprint(for peerID: PeerID) {
        verificationCoordinator.unverifyFingerprint(for: peerID)
    }

    @MainActor
    func loadVerifiedFingerprints() {
        verificationCoordinator.loadVerifiedFingerprints()
    }

    func setupNoiseCallbacks() {
        verificationCoordinator.setupNoiseCallbacks()
        vouchCoordinator.setupNoiseCallbacks()
        meshService.addPeerAuthenticatedObserver { [weak self] peerID, _ in
            Task { @MainActor [weak self] in
                self?.privateConversationCoordinator.exchangeNostrRouteIfEligible(with: peerID)
            }
        }
    }

    /// Whether the fingerprint currently counts as vouched (≥1 valid vouch
    /// from a voucher I verified, and no explicit verification of mine).
    @MainActor
    func isVouchedFingerprint(_ fingerprint: String) -> Bool {
        identityManager.isVouched(fingerprint: fingerprint)
    }

    // MARK: - BitchatDelegate Methods

    // MARK: - Command Handling

    /// Processes IRC-style commands starting with '/'.
    /// - Parameter command: The full command string including the leading slash
    /// - Note: Supports commands like /msg, /who, /slap, /clear, /help
    @MainActor
    func handleCommand(_ command: String) {
        let result = commandProcessor.process(command)

        switch result {
        case .success(let message):
            if let msg = message {
                addCommandOutput(msg)
            }
        case .error(let message):
            addCommandOutput(message)
        case .handled:
            // Command was handled, no message needed
            break
        }
    }

    /// Command output belongs in the conversation where the user typed the
    /// command; the public timeline is invisible while a DM is open. The DM
    /// selection is read *after* processing so commands that switch chats
    /// (`/msg`) print into the conversation they just opened.
    @MainActor
    private func addCommandOutput(_ content: String) {
        if let peerID = selectedPrivateChatPeer {
            addLocalPrivateSystemMessage(content, to: peerID)
        } else {
            addSystemMessage(content)
        }
    }

    /// Origin conversation for deferred command output, captured when the
    /// command is issued (before any async work starts).
    @MainActor
    func currentCommandDestination() -> CommandOutputDestination {
        if let peerID = selectedPrivateChatPeer {
            return .privateChat(peerID)
        }
        // Deferring commands (/ping) are rejected in geohash channels, so a
        // non-DM origin is always the #mesh timeline.
        return .meshTimeline
    }

    /// Routes deferred command output (async /ping results) into the
    /// conversation captured at issue time, immune to chat switches in the
    /// meantime. A DM result lands in the origin chat's history even if that
    /// chat is no longer selected (or was cleared — it then reappears as the
    /// first message when the chat is reopened).
    @MainActor
    func addCommandOutput(_ content: String, to destination: CommandOutputDestination) {
        switch destination {
        case .privateChat(let peerID):
            addLocalPrivateSystemMessage(content, to: peerID)
        case .meshTimeline:
            publicConversationCoordinator.addMeshOnlySystemMessage(content)
        }
    }

    // MARK: - Message Reception

    @MainActor
    func didReceiveTransportEvent(_ event: TransportEvent) {
        switch event {
        case .messageReceived(let message):
            _ = didReceiveTransportMessageSynchronously(message)

        case let .publicMessageReceived(
            peerID,
            nickname,
            content,
            timestamp,
            messageID
        ):
            transportEventCoordinator.didReceivePublicMessageSynchronously(
                from: peerID,
                nickname: nickname,
                content: content,
                timestamp: timestamp,
                messageID: messageID
            )

        case let .noisePayloadReceived(peerID, type, payload, timestamp):
            transportEventCoordinator.didReceiveNoisePayloadSynchronously(
                from: peerID,
                type: type,
                payload: payload,
                timestamp: timestamp
            )

        case let .groupMessageReceived(payload, timestamp):
            groupCoordinator.handleGroupMessagePayload(
                payload,
                timestamp: timestamp
            )

        case let .publicVoiceFrameReceived(
            peerID,
            nickname,
            payload,
            timestamp
        ):
            liveVoiceCoordinator.handlePublicVoiceFramePayload(
                from: peerID,
                nickname: nickname,
                payload: payload,
                timestamp: timestamp
            )

        case .peerConnected(let peerID):
            transportEventCoordinator.didConnectToPeerSynchronously(peerID)
            mediaTransferCoordinator.peerDidReconnect(peerID)

        case .peerDisconnected(let peerID):
            transportEventCoordinator.didDisconnectFromPeerSynchronously(peerID)
            mediaTransferCoordinator.peerDidDisconnect(peerID)

        case .peerListUpdated(let peers):
            peerListCoordinator.didUpdatePeerListSynchronously(peers)
            // A peer-list update follows every verified announce, which is
            // where a peer's `.vouch` capability actually arrives.
            vouchCoordinator.peersUpdated(peers)

        case let .messageDeliveryStatusUpdated(messageID, status):
            deliveryCoordinator.didUpdateMessageDeliveryStatus(
                messageID,
                status: status
            )

        case .readReceiptEvicted(let messageID):
            unmarkReadReceiptsSent([messageID])

        case .bluetoothStateUpdated(let state):
            updateBluetoothState(state)
        }
    }

    @MainActor
    func didReceiveTransportMessageSynchronously(_ message: BitchatMessage) -> Bool {
        transportEventCoordinator.didReceiveMessageSynchronously(message)
    }

    // MARK: - QR Verification API
    @MainActor
    func beginQRVerification(with qr: VerificationService.VerificationQR) -> Bool {
        verificationCoordinator.beginQRVerification(with: qr)
    }

    @MainActor
    func cleanupOldReadReceipts() {
        deliveryCoordinator.cleanupOldReadReceipts()
        auditConversationStore()
    }

    /// Periodic on-device verification of the `ConversationStore`'s
    /// correctness invariants, piggybacked on the read-receipt cleanup
    /// cadence (peer-list updates) so no extra timer exists. Loud on
    /// violation (one error line each), near-silent when healthy (sampled
    /// heartbeat: first + every Nth audit). The audit is O(total messages)
    /// and allocation-free while healthy — measured ~0.5 ms at 5k messages
    /// (see `PerformanceBaselineTests.testConversationStoreAudit`), cheap
    /// relative to its cadence, so it always runs.
    @MainActor
    private func auditConversationStore() {
        let appendCount = conversations.appendCount
        let totalMessages = conversations.totalMessageCount
        let conversationCount = conversations.conversationsByID.count
        // Skip redundant O(total messages) full scan on idle peer-list updates
        // when the store has not mutated since the previous clean audit.
        if storeAuditCount > 0,
           appendCount == storeAuditLastAppendCount,
           totalMessages == storeAuditLastTotalMessageCount,
           conversationCount == storeAuditLastConversationCount {
            return
        }

        storeAuditCount += 1
        let violations = conversations.auditInvariants()
        guard violations.isEmpty else {
            for violation in violations {
                SecureLogger.error("🚨 ConversationStore invariant violated: \(violation)", category: .session)
            }
            return
        }
        if storeAuditCount == 1 || storeAuditCount.isMultiple(of: TransportConfig.conversationStoreAuditLogInterval) {
            SecureLogger.debug(
                "Store audit OK: \(conversationCount) conversations, \(totalMessages) messages, map=\(conversations.messageIDMapCount), appends since last audit=\(appendCount - storeAuditLastAppendCount)",
                category: .session
            )
        }
        storeAuditLastAppendCount = appendCount
        storeAuditLastTotalMessageCount = totalMessages
        storeAuditLastConversationCount = conversationCount
    }

    func parseMentions(from content: String) -> [String] {
        composerCoordinator.parseMentions(from: content)
    }

    // MARK: - Delivery Tracking

    func didUpdateMessageDeliveryStatus(_ messageID: String, status: DeliveryStatus) {
        performDeliveryUpdate { coordinator in
            coordinator.didUpdateMessageDeliveryStatus(messageID, status: status)
        }
    }

    func updateMessageDeliveryStatus(_ messageID: String, status: DeliveryStatus) {
        performDeliveryUpdate { coordinator in
            coordinator.updateMessageDeliveryStatus(messageID, status: status)
        }
    }

    // MARK: - Helper for System Messages
    func addSystemMessage(_ content: String, timestamp: Date = Date()) {
        publicConversationCoordinator.addSystemMessage(content, timestamp: timestamp)
    }

    /// Add a system message to the mesh timeline only (never geohash).
    /// If mesh is currently active, also append to the visible `messages`.
    @MainActor
    func addMeshOnlySystemMessage(_ content: String) {
        publicConversationCoordinator.addMeshOnlySystemMessage(content)
    }

    /// Public helper to add a system message to the public chat timeline.
    /// Also persists the message into the active channel's backing store so it survives timeline rebinds.
    @MainActor
    func addPublicSystemMessage(_ content: String) {
        publicConversationCoordinator.addPublicSystemMessage(content)
    }

    /// Add a system message only if viewing a geohash location channel (never post to mesh).
    @MainActor
    func addGeohashOnlySystemMessage(_ content: String) {
        publicConversationCoordinator.addGeohashOnlySystemMessage(content)
    }

    /// Add a local system message to one specific geohash timeline, active or
    /// not. Used by the board's new-pin alerts to scope-match the pin's channel.
    @MainActor
    func addGeohashSystemMessage(_ content: String, geohash: String) {
        let systemMessage = BitchatMessage(
            sender: "system",
            content: content,
            timestamp: Date(),
            isRelay: false
        )
        appendGeohashMessageIfAbsent(systemMessage, toGeohash: geohash)
    }
    // Send a public message without adding a local user echo.
    // Used for emotes where we want a local system-style confirmation instead.
    @MainActor
    func sendPublicRaw(_ content: String) {
        publicConversationCoordinator.sendPublicRaw(content)
    }

    // Send a normal public message (with local echo) to the active channel.
    // CommandContextProvider hook for commands that post real messages
    // (`/pay`); only called when no private chat is selected.
    @MainActor
    func sendPublicMessage(_ content: String) {
        sendMessage(content)
    }

    /// Handle incoming public message. Returns `true` when the message was
    /// accepted into the timeline (not blocked, duplicate, rate-limited, or
    /// absorbed into an existing live-voice burst).
    @MainActor
    @discardableResult
    func handlePublicMessage(_ message: BitchatMessage) -> Bool {
        // Bridge hints are unauthenticated and may never suppress a genuine
        // BLE sender. Once the radio packet has passed BLE signature checks,
        // replace any earlier bridge alias before this row is enqueued.
        if !message.isBridged,
           let senderPeerID = message.senderPeerID,
           !senderPeerID.isGeoChat {
            BridgeService.shared.handleAuthenticatedRadioMessage(messageID: message.id)
        }
        // A finalized voice note whose burst already streamed in live swaps
        // into the existing bubble instead of appearing twice.
        if liveVoiceCoordinator.absorbFinalizedVoiceNote(message) { return false }
        return publicConversationCoordinator.handlePublicMessage(message)
    }

    /// Check for mentions and send notifications
    func checkForMentions(_ message: BitchatMessage) {
        publicConversationCoordinator.checkForMentions(message)
    }

    /// Send haptic feedback for special messages (iOS only)
    func sendHapticFeedback(for message: BitchatMessage) {
        publicConversationCoordinator.sendHapticFeedback(for: message)
    }
}

@MainActor
extension ChatViewModel {
    func enqueueLegacyPrivateMediaConsent(
        for peerID: PeerID,
        transferId: String,
        messageID: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        let request = LegacyPrivateMediaConsentRequest(
            id: UUID(),
            peerID: peerID,
            peerName: nicknameForPeer(peerID),
            transferId: transferId,
            messageID: messageID
        )
        pendingLegacyPrivateMediaConsents.append(PendingLegacyPrivateMediaConsent(
            request: request,
            completion: completion
        ))
        if legacyPrivateMediaConsentRequest == nil {
            legacyPrivateMediaConsentRequest = request
        }
    }

    func resolveLegacyPrivateMediaConsent(requestID: UUID, approved: Bool) {
        // SwiftUI may report both the selected button and the presentation
        // binding's dismissal. Resolve only the exact request that was shown;
        // a duplicate callback for it must not consume the next queued send.
        guard legacyPrivateMediaConsentRequest?.id == requestID,
              pendingLegacyPrivateMediaConsents.first?.request.id == requestID else {
            return
        }
        let resolved = pendingLegacyPrivateMediaConsents.removeFirst()
        // Drive the boolean presentation state through false before showing
        // the next queued per-send warning. Otherwise SwiftUI sees true→true,
        // closes the first dialog, and never presents the second.
        legacyPrivateMediaConsentRequest = nil
        resolved.completion(approved)
        presentNextLegacyPrivateMediaConsentDeferred()
    }

    func invalidateLegacyPrivateMediaConsent(transferId: String, messageID: String) {
        let invalidatedIDs = Set(
            pendingLegacyPrivateMediaConsents.compactMap { pending -> UUID? in
                let request = pending.request
                return request.transferId == transferId && request.messageID == messageID
                    ? request.id
                    : nil
            }
        )
        guard !invalidatedIDs.isEmpty else { return }

        pendingLegacyPrivateMediaConsents.removeAll {
            invalidatedIDs.contains($0.request.id)
        }
        if let currentID = legacyPrivateMediaConsentRequest?.id,
           invalidatedIDs.contains(currentID) {
            legacyPrivateMediaConsentRequest = nil
            presentNextLegacyPrivateMediaConsentDeferred()
        }
    }

    func cancelAllLegacyPrivateMediaConsents() {
        let pending = pendingLegacyPrivateMediaConsents
        pendingLegacyPrivateMediaConsents.removeAll()
        legacyPrivateMediaConsentRequest = nil
        for item in pending {
            item.completion(false)
        }
    }

    private func presentNextLegacyPrivateMediaConsentDeferred() {
        guard legacyPrivateMediaConsentRequest == nil,
              let nextRequestID = pendingLegacyPrivateMediaConsents.first?.request.id else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.legacyPrivateMediaConsentRequest == nil,
                  self.pendingLegacyPrivateMediaConsents.first?.request.id == nextRequestID else {
                return
            }
            self.legacyPrivateMediaConsentRequest = self.pendingLegacyPrivateMediaConsents[0].request
        }
    }
}
// End of ChatViewModel class
