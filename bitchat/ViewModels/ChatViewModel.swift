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
import Tor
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

private struct PendingPrivateChatClear {
    let peerID: PeerID
    let sourceConversationID: ConversationID
    let messages: [BitchatMessage]
    let otherMessageIDs: Set<String>
    let localPeerID: PeerID
    let nickname: String
    let outgoingMedia: [BitchatMessage]
}

/// Manages the application state and business logic for BitChat.
/// Acts as the primary coordinator between UI components and backend services,
/// implementing the BitchatDelegate protocol to handle network events.
final class ChatViewModel: ObservableObject, SynchronousMessageTransportEventDelegate, CommandContextProvider, GeohashParticipantContext {
    // Use MessageFormattingEngine.Patterns for regex matching (shared, precompiled)
    typealias Patterns = MessageFormattingEngine.Patterns

    typealias GeoOutgoingContext = (channel: GeohashChannel, event: NostrEvent, identity: NostrIdentity, teleported: Bool)

    @MainActor
    var canSendMediaInCurrentContext: Bool {
        if let peer = selectedPrivateChatPeer {
            // Media transfer is not wired for groups in v1 (sendFilePrivate
            // rejects the virtual group_ recipient), so keep the affordance off.
            return !(peer.isGeoDM || peer.isGeoChat || peer.isGroup)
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
    private lazy var outgoingCoordinator = ChatOutgoingCoordinator(context: self)
    private lazy var lifecycleCoordinator = ChatLifecycleCoordinator(context: self)
    private lazy var transportEventCoordinator = ChatTransportEventCoordinator(context: self)
    private lazy var peerListCoordinator = ChatPeerListCoordinator(context: self)
    private lazy var messageFormatter = ChatMessageFormatter(viewModel: self)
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
        asyncStartupSweep: true,
        asyncQuotaEnforcement: !TestEnvironment.isRunningTests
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
    @Published var allPeers: [BitchatPeer] = [] {
        didSet {
            guard oldValue.count != allPeers.count
                || zip(oldValue, allPeers).contains(where: { $0.peerID != $1.peerID }) else {
                return
            }
            meshPeerMembershipRevision &+= 1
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
    private let panicRecoveryOperations: PanicRecoveryOperations
    private let panicNetworkLifecycle: PanicNetworkLifecycle
    private var isPanicResetting = false
    /// Private group membership: keys in the keychain, metadata on disk.
    let groupStore: GroupStore
    let groupOutboxStore: GroupOutboxStore?
    let nostrPeerRouteStore: NostrPeerRouteStore
    /// Encrypted local persistence for private DMs and group chats, plus
    /// per-chat disappearing message timers.
    let encryptedHistoryStore: EncryptedHistoryStore
    private var historyPersistTask: Task<Void, Never>?
    private var expirationSweepTask: Task<Void, Never>?
    private let nicknameKey = "bitchat.nickname"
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
    // Ensure we set up DM subscription only once per app session
    var nostrHandlersSetup: Bool = false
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
    @MainActor private var queuedPrivateChatClears: [
        PendingPrivateChatClear
    ] = []
    @MainActor private var privateChatClearInFlight = false
    @MainActor private var privateChatClearGeneration: UInt64 = 0
    private var pendingLegacyPrivateMediaConsents: [PendingLegacyPrivateMediaConsent] = []

    private func performDeliveryUpdate(_ update: @escaping @MainActor (ChatDeliveryCoordinator) -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                update(deliveryCoordinator)
            }
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            update(self.deliveryCoordinator)
        }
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
    var sentReadReceipts: Set<String> = [] {  // messageID set
        didSet {
            guard oldValue != sentReadReceipts else { return }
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
    }

    /// Binds a GeoDM conversation key to the geohash whose derived identity owns it.
    @MainActor
    func registerGeoDMGeohash(_ geohash: String, for peerID: PeerID) {
        guard peerID.isGeoDM, !geohash.isEmpty else { return }
        geoDMGeohashByPeerID[peerID] = geohash
    }

    @MainActor
    func geohashForGeoDM(_ peerID: PeerID) -> String? {
        geoDMGeohashByPeerID[peerID]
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
        let oldCount = sentReadReceipts.count
        sentReadReceipts = sentReadReceipts.intersection(validMessageIDs)
        return oldCount - sentReadReceipts.count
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

    // MARK: - Private Conversation Store Intents
    // The sole mutation paths for private (direct) message state. Each op
    // forwards to the single-writer `ConversationStore`
    // (docs/CONVERSATION-STORE-DESIGN.md); the read-only `privateChats` /
    // `unreadPrivateMessages` views above are derived from the same store.

    /// Appends a private message in timestamp order. Returns `false` when a
    /// message with the same ID is already in that chat (O(1) dedup via the
    /// conversation's ID index).
    @MainActor
    @discardableResult
    func appendPrivateMessage(_ message: BitchatMessage, to peerID: PeerID) -> Bool {
        conversations.append(message, to: .directPeer(peerID))
    }

    /// Replace-or-append a private message by ID (media progress, mirrored
    /// copies); an existing message keeps its timeline position.
    @MainActor
    func upsertPrivateMessage(_ message: BitchatMessage, in peerID: PeerID) {
        conversations.upsertByID(message, in: .directPeer(peerID))
    }

    /// Applies a delivery status to a private message by ID. Returns `false`
    /// when the message is unknown or the update would downgrade the status
    /// (read beats delivered beats sent).
    @MainActor
    @discardableResult
    func setPrivateDeliveryStatus(_ status: DeliveryStatus, forMessageID messageID: String, peerID: PeerID) -> Bool {
        conversations.setDeliveryStatus(status, forMessageID: messageID, in: .directPeer(peerID))
    }

    /// Flags the peer's chat as unread (store unread state).
    @MainActor
    func markPrivateChatUnread(_ peerID: PeerID) {
        conversations.markUnread(.directPeer(peerID))
    }

    /// Clears the peer's unread flag (store unread state only; read-receipt
    /// sending stays in `PrivateChatManager.markAsRead`).
    @MainActor
    func markPrivateChatRead(_ peerID: PeerID) {
        conversations.markRead(.directPeer(peerID))
    }

    /// Empties the peer's chat but keeps the conversation alive (`/clear`).
    @MainActor
    func clearPrivateChat(_ peerID: PeerID) {
        let sourceConversationID = ConversationID.directPeer(peerID)
        // An active live-voice row owns an open FileHandle and may be
        // republished as frames/final media arrive. Treat it like an in-flight
        // arrival rather than unlinking its capture or removing its bubble.
        let messages = privateMessages(for: peerID).filter {
            !liveVoiceCoordinator.isLiveVoiceMessage($0)
        }
        let localPeerID = meshService.myPeerID.toShort()
        let currentNickname = nickname
        let mediaPrefixes = [
            MimeType.Category.audio.messagePrefix,
            MimeType.Category.image.messagePrefix,
            MimeType.Category.file.messagePrefix
        ]
        let outgoingMedia = messages.filter { message in
            guard mediaPrefixes.contains(where: {
                message.content.hasPrefix($0)
            }) else {
                return false
            }
            if let senderPeerID = message.senderPeerID {
                return senderPeerID.toShort() == localPeerID
            }
            return message.sender == currentNickname
                || message.sender.hasPrefix(currentNickname + "#")
        }

        // Send ownership is canceled at command time even when another clear
        // transaction is ahead in the queue. UI and files remain untouched
        // until this request's receiver journal commit succeeds.
        for message in outgoingMedia {
            mediaTransferCoordinator
                .cancelMediaTransferForConversationClear(
                    messageID: message.id
                )
        }

        queuedPrivateChatClears.append(PendingPrivateChatClear(
            peerID: peerID,
            sourceConversationID: sourceConversationID,
            messages: messages,
            otherMessageIDs: Set(
                privateChats
                    .filter { $0.key != peerID }
                    .flatMap { $0.value.map(\.id) }
            ),
            localPeerID: localPeerID,
            nickname: currentNickname,
            outgoingMedia: outgoingMedia
        ))
        startNextPrivateChatClearIfNeeded()
    }

    @MainActor
    private func startNextPrivateChatClearIfNeeded() {
        guard !privateChatClearInFlight,
              !queuedPrivateChatClears.isEmpty else {
            return
        }
        privateChatClearInFlight = true
        let request = queuedPrivateChatClears.removeFirst()
        let generation = privateChatClearGeneration
        performPrivateChatClear(
            request,
            generation: generation
        ) { [weak self] in
            guard let self,
                  self.privateChatClearGeneration == generation else {
                return
            }
            self.privateChatClearInFlight = false
            self.startNextPrivateChatClearIfNeeded()
        }
    }

    @MainActor
    private func performPrivateChatClear(
        _ request: PendingPrivateChatClear,
        generation: UInt64,
        completion: @escaping @MainActor () -> Void
    ) {
        guard privateChatClearGeneration == generation else {
            completion()
            return
        }
        let peerID = request.peerID
        let selectedConversationID = request.sourceConversationID
        let messagesToClear = request.messages
        guard !messagesToClear.isEmpty else {
            completion()
            return
        }

        // Capture the transaction's exact UI set before any off-main receipt
        // I/O. Messages arriving while the journal is written are not part of
        // this command and must remain visible.
        let capturedMessageIDs = Set(messagesToClear.map(\.id))
        let survivingMessageIDs = request.otherMessageIDs
        let mediaPrefixes = [
            MimeType.Category.audio.messagePrefix,
            MimeType.Category.image.messagePrefix,
            MimeType.Category.file.messagePrefix
        ]
        let localPeerID = request.localPeerID
        let isMedia: (BitchatMessage) -> Bool = { message in
            mediaPrefixes.contains(where: message.content.hasPrefix)
        }
        let isFromMe: (BitchatMessage) -> Bool = { [nickname = request.nickname] message in
            if let senderPeerID = message.senderPeerID {
                return senderPeerID.toShort() == localPeerID
            }
            return message.sender == nickname
                || message.sender.hasPrefix(nickname + "#")
        }

        let outgoingMedia = request.outgoingMedia

        let capturedExclusiveIDs =
            capturedMessageIDs.subtracting(survivingMessageIDs)
        let capturedIncomingMedia = messagesToClear.filter {
            isMedia($0) && !isFromMe($0)
        }
        let capturedStableMediaIDs = Set(
            capturedIncomingMedia.compactMap { message in
                PrivateMediaMessageIdentity.isStableID(message.id)
                    ? message.id
                    : nil
            }
        )

        func currentRemovalPlan() -> [ConversationID: Set<String>] {
            // Identity handoff removes the source conversation and inserts its
            // rows elsewhere. The old source may then be recreated by a new
            // arrival before journal I/O finishes, so always scan all direct
            // conversations. Only IDs exclusive at command time may follow a
            // migration; shared aliases remain outside the source.
            var plan: [ConversationID: Set<String>] = [:]
            for (conversationID, conversation) in
                conversations.conversationsByID {
                guard case .direct = conversationID else { continue }
                let eligibleIDs = conversationID == selectedConversationID
                    ? capturedMessageIDs
                    : capturedExclusiveIDs
                let matchingIDs = Set(conversation.messages.map(\.id))
                    .intersection(eligibleIDs)
                if !matchingIDs.isEmpty {
                    plan[conversationID] = matchingIDs
                }
            }
            return plan
        }

        func hasRemainingCopy(
            of messageID: String,
            after plan: [ConversationID: Set<String>]
        ) -> Bool {
            conversations.conversationsByID.contains { conversationID, conversation in
                guard case .direct = conversationID else { return false }
                return conversation.messages.contains { message in
                    message.id == messageID
                        && plan[conversationID]?.contains(messageID) != true
                }
            }
        }

        @MainActor
        func continueClear(
            persisted: Bool,
            durableStableIDs: Set<String>
        ) {
            guard privateChatClearGeneration == generation else {
                completion()
                return
            }
            guard persisted else {
                SecureLogger.error(
                    "Refusing to clear private chat without durable media tombstones peer=\(peerID.id.prefix(8))…",
                    category: .session
                )
                notifyPrivateMediaDeletionRefused(peerID: peerID)
                completion()
                return
            }

            let plan = currentRemovalPlan()
            let newlyLastStableIDs = Set(
                capturedStableMediaIDs.filter {
                    !durableStableIDs.contains($0)
                        && !hasRemainingCopy(of: $0, after: plan)
                }
            )
            if !newlyLastStableIDs.isEmpty {
                persistDeletedPrivateMedia(
                    messageIDs: Array(newlyLastStableIDs).sorted()
                ) { persisted in
                    continueClear(
                        persisted: persisted,
                        durableStableIDs:
                            durableStableIDs.union(newlyLastStableIDs)
                    )
                }
                return
            }

            // A stable receiver tombstone is global for that message ID.
            // Remove any alias that arrived while journal I/O was in flight.
            if !durableStableIDs.isEmpty {
                let directConversationIDs = conversations
                    .conversationsByID.keys.filter {
                        if case .direct = $0 { return true }
                        return false
                    }
                for conversationID in directConversationIDs {
                    conversations.removeMessages(from: conversationID) {
                        durableStableIDs.contains($0.id)
                    }
                }
            }

            // Outgoing media mirrors the incoming alias protection: an ID
            // whose copy survives in a conversation this clear does not
            // touch (identity-alias handoff) keeps that bubble and its local
            // file. Only IDs with no surviving copy are removed from every
            // direct conversation and have their payload unlinked.
            let outgoingPlan = currentRemovalPlan()
            let removableOutgoingMedia = outgoingMedia.filter {
                !hasRemainingCopy(of: $0.id, after: outgoingPlan)
            }
            for message in removableOutgoingMedia {
                mediaTransferCoordinator.cleanupOutgoingLocalFile(
                    forMessage: message
                )
            }
            let removableOutgoingIDs = Set(
                removableOutgoingMedia.map(\.id)
            )
            if !removableOutgoingIDs.isEmpty {
                let directConversationIDs = conversations
                    .conversationsByID.keys.filter {
                        if case .direct = $0 { return true }
                        return false
                    }
                for conversationID in directConversationIDs {
                    conversations.removeMessages(from: conversationID) {
                        removableOutgoingIDs.contains($0.id)
                    }
                }
            }

            // Stable payload cleanup belongs entirely to the durable receiver
            // journal. Legacy/raw incoming payloads have no durable identity,
            // so once their bubbles are gone the transport's gated cleanup
            // decides per basename: unlink when unreferenced, or leave any
            // pending/reserved path for bounded quota cleanup.
            let finalPlan = currentRemovalPlan()

            for (conversationID, messageIDs) in finalPlan {
                conversations.removeMessages(from: conversationID) {
                    messageIDs.contains($0.id)
                }
            }
            cleanupLegacyIncomingMediaPayloads(for: capturedIncomingMedia)
            completion()
        }

        let initialPlan = currentRemovalPlan()
        let initialStableIDs = Set(
            capturedStableMediaIDs.filter {
                !hasRemainingCopy(of: $0, after: initialPlan)
            }
        )
        persistDeletedPrivateMedia(
            messageIDs: Array(initialStableIDs).sorted()
        ) { persisted in
            continueClear(
                persisted: persisted,
                durableStableIDs: initialStableIDs
            )
        }
    }

    /// Removes the peer's chat entirely, including unread state.
    @MainActor
    func removePrivateChat(_ peerID: PeerID) {
        conversations.removeConversation(.directPeer(peerID))
    }

    /// Moves all messages from `oldPeerID`'s chat into `newPeerID`'s chat
    /// (ephemeral↔stable peer-ID handoff): dedups by ID, preserves order,
    /// carries unread state, migrates disappearing timer with strictest-wins
    /// reconciliation, and removes the old chat.
    @MainActor
    func migratePrivateChat(from oldPeerID: PeerID, to newPeerID: PeerID) {
        encryptedHistoryStore.migrateTimer(from: oldPeerID, to: newPeerID)
        conversations.migrateConversation(from: .directPeer(oldPeerID), to: .directPeer(newPeerID))
        pruneExpiredPrivateMessages(for: newPeerID)
        scheduleNextExpirationSweep()
    }

    /// Reconciles the destination peer ID's disappearing timer with the source
    /// without removing the source (used for partial migrations).
    @MainActor
    func reconcileDisappearingTimer(from sourcePeerID: PeerID, to destinationPeerID: PeerID) {
        encryptedHistoryStore.reconcileTimer(from: sourcePeerID, to: destinationPeerID)
        pruneExpiredPrivateMessages(for: destinationPeerID)
        scheduleNextExpirationSweep()
    }

    /// A single private chat's timeline, read straight from the store —
    /// an O(1) lookup that skips the `privateChats` dictionary build. The
    /// context protocols' simple per-peer reads dispatch here.
    @MainActor
    func privateMessages(for peerID: PeerID) -> [BitchatMessage] {
        conversations.conversationsByID[.directPeer(peerID)]?.messages ?? []
    }

    /// `true` when any private chat contains a message with `messageID`
    /// (O(1) per conversation via the store's ID indexes).
    @MainActor
    func privateChatsContainMessage(withID messageID: String) -> Bool {
        conversations.directConversationsContainMessage(withID: messageID)
    }

    /// Removes a message by ID from every private chat that contains it,
    /// dropping chats that become empty. Returns the removed message, if any.
    @MainActor
    @discardableResult
    func removePrivateMessage(withID messageID: String) -> BitchatMessage? {
        var removed: BitchatMessage?
        for (id, conversation) in conversations.conversationsByID {
            guard case .direct = id, conversation.containsMessage(withID: messageID) else { continue }
            let message = conversations.removeMessage(withID: messageID, from: id)
            removed = removed ?? message
            if conversation.messages.isEmpty {
                conversations.removeConversation(id)
            }
        }
        return removed
    }

    // MARK: - Public Conversation Store Intents
    // The sole mutation paths for public (mesh/geohash) message state,
    // mirroring the private intents above. The store's per-conversation cap
    // and timestamp-ordered insert replace `PublicTimelineStore`'s trim and
    // the pipeline's late-insert positioning; the read-only `messages` shim
    // above is derived from the same store.

    /// Appends a public message in timestamp order. Returns `false` when a
    /// message with the same ID is already in that conversation (O(1) dedup
    /// via the conversation's ID index).
    @MainActor
    @discardableResult
    func appendPublicMessage(_ message: BitchatMessage, to conversationID: ConversationID) -> Bool {
        conversations.append(message, to: conversationID)
    }

    @MainActor
    @discardableResult
    func appendPublicMessages(_ messages: [BitchatMessage], to conversationID: ConversationID) -> [BitchatMessage] {
        conversations.appendBatch(messages, to: conversationID)
    }

    /// Appends a geohash message if absent. Returns `true` when stored
    /// (the legacy `PublicTimelineStore.appendIfAbsent` contract).
    @MainActor
    @discardableResult
    func appendGeohashMessageIfAbsent(_ message: BitchatMessage, toGeohash geohash: String) -> Bool {
        conversations.append(message, to: .geohash(geohash.lowercased()))
    }

    /// A public (mesh/geohash) channel's full timeline.
    @MainActor
    func publicMessages(for channel: ChannelID) -> [BitchatMessage] {
        conversations.conversation(for: ConversationID(channelID: channel)).messages
    }

    /// `true` when the conversation contains a message with `messageID`.
    @MainActor
    func publicConversationContainsMessage(withID messageID: String, in conversationID: ConversationID) -> Bool {
        conversations.conversationsByID[conversationID]?.containsMessage(withID: messageID) ?? false
    }

    @MainActor
    func bridgeInjectedPublicMessageIsPresent(withID messageID: String) -> Bool {
        publicMessagePipeline.containsMessage(withID: messageID) ||
            publicConversationContainsMessage(withID: messageID, in: .mesh)
    }

    /// Removes a message by ID from whichever public conversation contains
    /// it. Returns the removed message, if any.
    @MainActor
    @discardableResult
    func removePublicMessage(withID messageID: String) -> BitchatMessage? {
        publicMessagePipeline.removeMessage(withID: messageID)
        return conversations.removePublicMessage(withID: messageID)
    }

    /// Replaces an unauthenticated bridge alias with a later authenticated
    /// radio row. In addition to both storage layers, clear the content-window
    /// marker written by an already-flushed alias or it would suppress the
    /// genuine row during the next public-message batch.
    @MainActor
    func removeBridgeInjectedPublicMessage(withID messageID: String) {
        publicMessagePipeline.removeMessage(withID: messageID)
        guard let removed = conversations.removePublicMessage(withID: messageID) else { return }
        deduplicationService.forgetContent(removed.content, ifRecordedAt: removed.timestamp)
    }

    /// Removes every message matching `predicate` from a geohash
    /// conversation (block-user purge).
    @MainActor
    func removePublicMessages(fromGeohash geohash: String, where predicate: (BitchatMessage) -> Bool) {
        conversations.removeMessages(from: .geohash(geohash.lowercased()), where: predicate)
    }

    /// Empties a public conversation's timeline (`/clear`).
    @MainActor
    func clearPublicConversation(_ conversationID: ConversationID) {
        conversations.clear(conversationID)
    }

    func purgeArchivedPublicMessages() {
        (meshService as? MeshPublicArchiving)?.purgeAllArchivedPublicMessages()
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

    // Single-writer: mutate only via `queueGeohashSystemMessage(_:)` /
    // `drainPendingGeohashSystemMessages()` above.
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
            persistsToDisk: !TestEnvironment.isRunningTests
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
                if self.changeAffectsDirectConversation(change) {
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

    // MARK: - Encrypted Local History & Disappearing Timers

    func disappearingTimer(for peerID: PeerID) -> DisappearingTimer {
        encryptedHistoryStore.timer(for: peerID)
    }

    func setDisappearingTimer(_ timer: DisappearingTimer, for peerID: PeerID) {
        encryptedHistoryStore.setTimer(timer, for: peerID)
        pruneExpiredPrivateMessages(for: peerID)
        scheduleNextExpirationSweep()
        flushPersistedPrivateHistorySynchronously()
    }

    func pruneAllExpiredPrivateMessages(now: Date = Date()) {
        var didRemove = false
        for (id, _) in conversations.conversationsByID {
            guard case .direct(let handle) = id else { continue }
            let peerID = handle.routingPeerID
            let timer = encryptedHistoryStore.timer(for: peerID)
            guard let duration = timer.duration, duration > 0 else { continue }
            let cutoff = now.addingTimeInterval(-duration)
            let beforeCount = conversations.conversationsByID[id]?.messages.count ?? 0
            conversations.removeMessages(from: id) { $0.timestamp < cutoff }
            let afterCount = conversations.conversationsByID[id]?.messages.count ?? 0
            if afterCount < beforeCount {
                didRemove = true
            }
        }
        if didRemove {
            schedulePersistPrivateHistory()
        }
        scheduleNextExpirationSweep(now: now)
    }

    func flushPersistedPrivateHistorySynchronously() {
        historyPersistTask?.cancel()
        historyPersistTask = nil
        guard !isPanicResetting else { return }
        encryptedHistoryStore.save(
            from: conversations,
            nostrKeyMapping: nostrKeyMapping,
            geoDMGeohashByPeerID: geoDMGeohashByPeerID,
            sentReadReceipts: sentReadReceipts,
            synchronous: true
        )
    }

    func clearPersistedPrivateHistory() {
        historyPersistTask?.cancel()
        historyPersistTask = nil
        encryptedHistoryStore.clearPersistedHistory()
        if readReceiptsDefaults.object(forKey: "sentReadReceipts") != nil {
            readReceiptsDefaults.removeObject(forKey: "sentReadReceipts")
        }
    }

    func isConversationMuted(for peerID: PeerID) -> Bool {
        let muted = InboxMutedChats.mutedKeys()
        guard !muted.isEmpty else { return false }
        if muted.contains(peerID.id) {
            return true
        }
        if !peerID.isGroup,
           let fingerprint = getFingerprint(for: peerID),
           muted.contains(fingerprint) {
            return true
        }
        return false
    }

    func setInboxConversationUnread(_ unread: Bool, for peerID: PeerID, pinKey: String) {
        let targetFingerprint = peerID.isGroup
            ? nil
            : (getFingerprint(for: peerID) ?? (pinKey != peerID.id ? pinKey : nil))
        var targetPeerIDs: Set<PeerID> = [peerID]
        if let targetFingerprint {
            for (id, _) in conversations.conversationsByID {
                guard case .direct(let handle) = id else { continue }
                let candidate = handle.routingPeerID
                if getFingerprint(for: candidate) == targetFingerprint {
                    targetPeerIDs.insert(candidate)
                }
            }
        }
        for target in targetPeerIDs {
            if unread {
                markPrivateChatUnread(target)
            } else {
                markPrivateChatRead(target)
            }
        }
        flushPersistedPrivateHistorySynchronously()
    }

    /// Deletes a chat from the Chats inbox: leaves the group (for groups) or
    /// removes all matching direct conversation history, timer, pin, and
    /// favorite entry (for 1:1 DMs), then flushes encrypted history to disk.
    func deleteInboxConversation(peerID: PeerID, pinKey: String, isGroup: Bool) {
        InboxPinnedChats.unpin(pinKey)
        InboxMutedChats.unmute(pinKey)

        if isGroup {
            _ = groupCoordinator.leaveGroup(peerID: peerID)
            encryptedHistoryStore.setTimer(.off, for: peerID)
            flushPersistedPrivateHistorySynchronously()
            return
        }

        let targetFingerprint = getFingerprint(for: peerID) ?? (pinKey != peerID.id ? pinKey : nil)
        var peerIDsToRemove: Set<PeerID> = [peerID]
        for (id, _) in conversations.conversationsByID {
            guard case .direct(let handle) = id else { continue }
            let candidate = handle.routingPeerID
            if candidate == peerID {
                peerIDsToRemove.insert(candidate)
            } else if let targetFingerprint, getFingerprint(for: candidate) == targetFingerprint {
                peerIDsToRemove.insert(candidate)
            }
        }

        if let selected = selectedPrivateChatPeer, peerIDsToRemove.contains(selected) {
            endPrivateChat()
        }

        for id in peerIDsToRemove {
            conversations.removeConversation(.directPeer(id))
            encryptedHistoryStore.setTimer(.off, for: id)
            geoDMGeohashByPeerID.removeValue(forKey: id)
        }
        _ = pruneSentReadReceipts(keeping: conversations.directMessageIDs())

        // Remove any favorite entry for this contact so the deleted chat
        // doesn't immediately reappear as an empty favorite row in the inbox.
        // Notify the peer first so they don't keep treating the relationship
        // as mutual.
        if let targetFingerprint {
            for (noiseKey, rel) in FavoritesPersistenceService.shared.favorites
            where noiseKey.sha256Fingerprint() == targetFingerprint {
                if rel.isFavorite {
                    messageRouter.sendFavoriteNotification(to: PeerID(hexData: noiseKey), isFavorite: false)
                    FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: noiseKey)
                }
            }
        }

        flushPersistedPrivateHistorySynchronously()
    }

    private func pruneExpiredPrivateMessages(for peerID: PeerID, now: Date = Date()) {
        let timer = encryptedHistoryStore.timer(for: peerID)
        guard let duration = timer.duration, duration > 0 else { return }
        let cutoff = now.addingTimeInterval(-duration)
        conversations.removeMessages(from: .directPeer(peerID)) { $0.timestamp < cutoff }
    }

    private func pruneExpiredIfIncomingDirectChange(_ change: ConversationChange, now: Date = Date()) {
        let targetID: ConversationID
        switch change {
        case .appended(let id, _), .updated(let id, _):
            targetID = id
        default:
            return
        }
        guard case .direct(let handle) = targetID else { return }
        let peerID = handle.routingPeerID
        let timer = encryptedHistoryStore.timer(for: peerID)
        guard let duration = timer.duration, duration > 0 else { return }
        let cutoff = now.addingTimeInterval(-duration)
        guard let conversation = conversations.conversationsByID[targetID],
              conversation.messages.contains(where: { $0.timestamp < cutoff }) else {
            return
        }
        conversations.removeMessages(from: targetID) { $0.timestamp < cutoff }
    }

    private func scheduleNextExpirationSweep(now: Date = Date()) {
        expirationSweepTask?.cancel()
        expirationSweepTask = nil
        guard !TestEnvironment.isRunningTests, !isPanicResetting else { return }

        var earliestExpiration: Date?
        for (id, conversation) in conversations.conversationsByID {
            guard case .direct(let handle) = id else { continue }
            let timer = encryptedHistoryStore.timer(for: handle.routingPeerID)
            guard let duration = timer.duration, duration > 0 else { continue }
            for message in conversation.messages {
                let expiresAt = message.timestamp.addingTimeInterval(duration)
                if let current = earliestExpiration {
                    if expiresAt < current { earliestExpiration = expiresAt }
                } else {
                    earliestExpiration = expiresAt
                }
            }
        }

        guard let earliestExpiration else { return }
        let delaySeconds = max(1.0, min(3_600.0, earliestExpiration.timeIntervalSince(now)))
        expirationSweepTask = Task { @MainActor [weak self] in
            let nanos = UInt64(delaySeconds * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self, !self.isPanicResetting else { return }
            self.pruneAllExpiredPrivateMessages()
        }
    }

    private func restorePersistedPrivateHistoryIfEnabled() {
        if TestEnvironment.isRunningTests {
            guard let snapshot = encryptedHistoryStore.load() else { return }
            applyRestoredPrivateHistory(snapshot)
            return
        }
        encryptedHistoryStore.loadAsync { [weak self] snapshot in
            guard let self, let snapshot, !self.isPanicResetting else { return }
            self.applyRestoredPrivateHistory(snapshot)
        }
    }

    private func applyRestoredPrivateHistory(_ snapshot: EncryptedHistoryStore.Snapshot) {
        for (rawPeerID, nostrKey) in snapshot.nostrKeyMapping where nostrKeyMapping[PeerID(str: rawPeerID)] == nil {
            nostrKeyMapping[PeerID(str: rawPeerID)] = nostrKey
        }
        for (rawPeerID, geohash) in snapshot.geoDMGeohashByPeerID where geoDMGeohashByPeerID[PeerID(str: rawPeerID)] == nil {
            geoDMGeohashByPeerID[PeerID(str: rawPeerID)] = geohash
        }
        if !snapshot.sentReadReceipts.isEmpty {
            sentReadReceipts.formUnion(snapshot.sentReadReceipts)
        }
        let unreadSet = Set(snapshot.unreadPeerIDs)
        for (rawPeerID, messages) in snapshot.messagesByPeerID where !messages.isEmpty {
            let peerID = PeerID(str: rawPeerID)
            let convID = ConversationID.directPeer(peerID)
            _ = conversations.appendBatch(messages, to: convID)
            if unreadSet.contains(rawPeerID) {
                conversations.markUnread(convID)
            }
        }
        scheduleNextExpirationSweep()
    }

    private func schedulePersistPrivateHistory() {
        guard !isPanicResetting, PrivacyModeSettings.persistPrivateHistory else { return }
        historyPersistTask?.cancel()
        historyPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, let self, !self.isPanicResetting else { return }
            self.encryptedHistoryStore.save(
                from: self.conversations,
                nostrKeyMapping: self.nostrKeyMapping,
                geoDMGeohashByPeerID: self.geoDMGeohashByPeerID,
                sentReadReceipts: self.sentReadReceipts
            )
            self.historyPersistTask = nil
        }
    }

    private func changeAffectsDirectConversation(_ change: ConversationChange) -> Bool {
        switch change {
        case .appended(let id, _),
             .updated(let id, _),
             .statusChanged(let id, _, _),
             .messageRemoved(let id, _),
             .cleared(let id),
             .removed(let id),
             .unreadChanged(let id, _):
            if case .direct = id { return true }
            return false
        case .migrated(let from, let to):
            if case .direct = from { return true }
            if case .direct = to { return true }
            return false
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
    func hasUnreadMessages(for peerID: PeerID) -> Bool {
        peerIdentityCoordinator.hasUnreadMessages(for: peerID)
    }

    @MainActor
    @discardableResult
    func toggleFavorite(peerID: PeerID) -> FavoriteToggleOutcome {
        peerIdentityCoordinator.toggleFavorite(peerID: peerID)
    }

    @MainActor
    func isFavorite(peerID: PeerID) -> Bool {
        peerIdentityCoordinator.isFavorite(peerID: peerID)
    }

    // MARK: - Friend Invites

    @MainActor
    func buildMyFriendInvite() -> FriendInvite? {
        let noisePubKey = meshService.noiseStaticPublicKeyData()
        let signingPubKey = meshService.noiseSigningPublicKeyData()
        guard noisePubKey.count == 32,
              signingPubKey.count == 32,
              let nostrIdentity = try? idBridge.getCurrentNostrIdentity() else {
            return nil
        }
        return FriendInvite.makeSigned(
            nickname: nickname,
            noisePublicKey: noisePubKey,
            signingPublicKey: signingPubKey,
            nostrIdentity: nostrIdentity
        )
    }

    @MainActor
    func acceptFriendInvite(_ invite: FriendInvite) -> Result<PeerID, FriendInviteError> {
        let myNoiseKey = meshService.noiseStaticPublicKeyData()
        guard myNoiseKey.count == 32 else {
            return .failure(.missingOwnIdentity)
        }
        if myNoiseKey == invite.noisePublicKey {
            return .failure(.cannotInviteSelf)
        }

        let fingerprint = invite.noiseFingerprint
        identityManager.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: invite.noisePublicKey,
            signingPublicKey: invite.signingPublicKey,
            claimedNickname: invite.nickname
        )

        // Accepting someone's personal invite link establishes mutual Nostr
        // reachability immediately (single atomic Keychain write + notification)
        // and sends our signed identity bundle so the remote inviter can verify
        // and store our Noise/signing/Nostr keys.
        FavoritesPersistenceService.shared.establishMutualFavorite(
            peerNoisePublicKey: invite.noisePublicKey,
            peerNostrPublicKey: invite.nostrNpub,
            peerNickname: invite.nickname
        )
        nostrPeerRouteStore.upsert(
            noisePublicKey: invite.noisePublicKey,
            nostrPubkey: invite.nostrNpub,
            nickname: invite.nickname
        )
        syncDirectNostrRoutes()

        if let (hrp, data) = try? Bech32.decode(invite.nostrNpub), hrp == "npub" {
            registerNostrKeyMapping(data.hexEncodedString(), for: invite.stablePeerID)
        }

        if let myInvite = buildMyFriendInvite(),
           let nostrTransport = messageRouter.nostrTransport {
            nostrTransport.sendFriendInviteAcceptance(
                to: invite.stablePeerID,
                payload: myInvite.favoriteAcceptancePayload()
            )
        } else {
            sendFavoriteNotificationViaNostr(noisePublicKey: invite.noisePublicKey, isFavorite: true)
        }
        unifiedPeerService.refreshPeers()
        startPrivateChat(with: invite.stablePeerID)
        return .success(invite.stablePeerID)
    }

    @MainActor
    func registerVerifiedFriendInviteIdentity(_ invite: FriendInvite) {
        identityManager.upsertCryptographicIdentity(
            fingerprint: invite.noiseFingerprint,
            noisePublicKey: invite.noisePublicKey,
            signingPublicKey: invite.signingPublicKey,
            claimedNickname: invite.nickname
        )
        nostrPeerRouteStore.upsert(
            noisePublicKey: invite.noisePublicKey,
            nostrPubkey: invite.nostrNpub,
            nickname: invite.nickname
        )
        syncDirectNostrRoutes()
        if let (hrp, data) = try? Bech32.decode(invite.nostrNpub), hrp == "npub" {
            registerNostrKeyMapping(data.hexEncodedString(), for: invite.stablePeerID)
        }
        unifiedPeerService.refreshPeers()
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

        if let mapped = nostrKeyMapping[peerID]?.lowercased(),
           let gh = currentGeohash,
           let myIdentity = try? idBridge.deriveIdentity(forGeohash: gh) {
            if mapped == myIdentity.publicKeyHex.lowercased() { return true }
        }

        if let gh = currentGeohash,
           let myIdentity = try? idBridge.deriveIdentity(forGeohash: gh) {
            if peerID == PeerID(nostr: myIdentity.publicKeyHex) { return true }
            let suffix = myIdentity.publicKeyHex.suffix(4)
            let expected = (nickname + "#" + suffix).lowercased()
            if let display = displayName?.lowercased(), display == expected { return true }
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
    func blockGeohashUser(pubkeyHexLowercased: String, displayName: String) {
        publicConversationCoordinator.blockGeohashUser(
            pubkeyHexLowercased: pubkeyHexLowercased,
            displayName: displayName
        )
    }
    @MainActor
    func unblockGeohashUser(pubkeyHexLowercased: String, displayName: String) {
        publicConversationCoordinator.unblockGeohashUser(
            pubkeyHexLowercased: pubkeyHexLowercased,
            displayName: displayName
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

    func currentPublicSender() -> (name: String, peerID: PeerID) {
        publicConversationCoordinator.currentPublicSender()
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

        messageRouter.nostrTransport?.updateAdditionalNostrRoutes(routes)
        let hasHybridNostr = groupStore.hasActiveMultiMemberGroup || !routes.isEmpty
        if networkActivationAllowed && !TestEnvironment.isRunningTests {
            NetworkActivationService.shared.setHasNostrGroups(hasHybridNostr)
        }
    }

    /// True when `peerID` has a known 1:1 Nostr route via mutual favorite,
    /// mutual-DM Noise exchange, or shared encrypted group membership.
    func hasDirectNostrRoute(for peerID: PeerID) -> Bool {
        if let nostr = messageRouter.nostrTransport, nostr.isPeerReachable(peerID) {
            return true
        }
        if nostrPeerRouteStore.nostrPubkeyHex(forPeerID: peerID) != nil {
            return true
        }
        let short = peerID.toShort()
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

    // MARK: - Emergency Functions

    // PANIC: Emergency data clearing for activist safety
    @MainActor
    @discardableResult
    func panicClearAllData(restartServices: Bool = true) -> Bool {
        panicRecoveryBlocked = true
        isPanicResetting = true
        defer { isPanicResetting = false }

        // Stop internet and location-presence work before clearing identity or
        // state. These services cancel their subscriptions and delayed tasks,
        // so old callbacks cannot reconnect during the transaction.
        panicNetworkLifecycle.stop()

        // Establish both independent durable intents before erasing anything.
        // `wipeMedia` will still attempt deletion if neither write succeeds.
        let recoveryIntent = panicRecoveryOperations.begin()

        // Quiesce the mesh before clearing stores. Identity replacement below
        // deliberately stays stopped until media deletion and marker commit.
        if let panicTransport = meshService as? PanicResettingTransport {
            panicTransport.suspendForPanicReset()
        } else {
            meshService.emergencyDisconnectAll()
        }

        // Invalidate detached media preparation, in-flight geohash PoW mining,
        // uncommitted public timeline batches, and close live capture file
        // handles before clearing state or removing the media directory.
        outgoingCoordinator.resetForPanic()
        publicMessagePipeline.reset()
        mediaTransferCoordinator.resetForPanic()
        liveVoiceCoordinator.resetForPanic()
        privateChatClearGeneration &+= 1
        queuedPrivateChatClears.removeAll(keepingCapacity: false)
        privateChatClearInFlight = false

        // Remove delivered and pending local notifications from Notification Center.
        NotificationService.shared.clearAllNotificationsForPanic()

        // Deny and release any clear-media confirmations before identities,
        // message state, and local files are wiped.
        cancelAllLegacyPrivateMediaConsents()

        // Clear all messages (public timelines and private chats live in the
        // single-writer ConversationStore; the derived `messages` view and
        // the legacy mirror empty with it)
        conversations.clearAll()
        pendingGeohashSystemMessages.removeAll()
        InboxPinnedChats.clear()
        InboxMutedChats.clear()

        // Delete all keychain data (including Noise and Nostr keys)
        let keychainWipeCompleted = keychain.deleteAllKeychainData()
        if !keychainWipeCompleted {
            SecureLogger.error(
                "Panic keychain cleanup incomplete; recovery remains pending",
                category: .security
            )
        }

        // Clear UserDefaults identity data
        userDefaults.removeObject(forKey: "bitchat.noiseIdentityKey")
        userDefaults.removeObject(forKey: "bitchat.messageRetentionKey")

        // Wipe persisted location state (selected channel, teleport set,
        // bookmarks). For an activist-safety wipe, where the user has been is
        // exactly the data an adversary inspecting the device wants. The app
        // runs on `LocationChannelManager.shared` (AppRuntime injects it), so
        // this wipes the process-wide state there; a test's own manager keeps
        // the wipe from resetting the channel under every other test.
        locationManager.panicWipe()

        // Reset nickname to anonymous
        nickname = "anon\(Int.random(in: 1000...9999))"
        userDefaults.set(nickname, forKey: nicknameKey)

        // Clear favorites and peer mappings
        // Clear through SecureIdentityStateManager instead of directly
        identityManager.clearAllIdentityData()
        peerIdentityStore.clearAll()
        unifiedPeerService.resetForPanic()
        allPeers = []
        peerIndex.removeAll(keepingCapacity: false)
        locationPresenceStore.reset()
        publicRateLimiter.reset()
        TransferProgressManager.shared.resetForPanic()
        messageFormatter.resetForPanic()
        lastGeoNotificationAt.removeAll(keepingCapacity: false)
        sentGeoDeliveryAcks.removeAll(keepingCapacity: false)
        if !TestEnvironment.isRunningTests {
            ClipboardHelper.clearForPanic()
        }

        // Clear persistent favorites from keychain
        FavoritesPersistenceService.shared.clearAllFavorites()

        // Drop courier mail carried for third parties (memory and disk),
        // our own queued outbox, encrypted private history, the carried
        // public history, and the counters describing all of it
        historyPersistTask?.cancel()
        historyPersistTask = nil
        expirationSweepTask?.cancel()
        expirationSweepTask = nil
        encryptedHistoryStore.wipe()
        PrivacyModeSettings.resetForPanic(in: userDefaults)
        CourierStore.shared.wipe()
        BridgeCourierService.shared.wipe()
        BridgeService.shared.resetForPanic()
        GatewayService.shared.resetForPanic()
        messageRouter.wipeOutbox()
        GossipMessageArchive.wipeDefault()

        // Ambient-liveliness bookkeeping: sampled nearby-chat previews, the
        // daily sightings tally, and legacy persisted activity keys
        GeohashChatActivityTracker.shared.clear()
        MeshSightingsTracker.shared.clear()
        UserDefaults.standard.removeObject(forKey: "chat.bitchat.storeAndForwardMetrics")
        MeshEchoSettings.reset()
        NotificationPrivacySettings.reset()
        ComposerDraftStore.reset()
        // A hand-added relay names an operator someone chose to route through,
        // which is the kind of trace a wipe should not leave behind.
        NostrRelaySettings.reset()
        // Live voice streams before release and plays strangers out loud, so a
        // wiped device comes back with it off, like a fresh install.
        PTTSettings.reset()
        NearbyNotesCounter.shared.resetForPanic()
        HomeFeedManager.shared.resetForPanic()
        LocationNotesPool.shared.resetForPanic()
        LocationNotesDependencies.clearCachedIdentitiesForPanic()
        NostrFollowsStore.shared.resetForPanic()
        NostrProfileStore.shared.resetForPanic()
        BlossomMediaService.shared.resetForPanic()
        WaveformCache.shared.resetForPanic()
        ImageDownsampler.resetForPanic()
        CashuTokenDecoder.resetForPanic()
        Color.clearPeerColorCache()

        // Drop private group outbox, keys, and rosters (keychain + disk)
        groupCoordinator.resetForPanic()
        groupStore.wipe()
        nostrPeerRouteStore.wipe()
        privateConversationCoordinator.resetForPanic()
        messageRouter.nostrTransport?.updateAdditionalNostrRoutes([:])
        // Drop cached peers' prekey bundles (who we could write to is
        // metadata too). Our own prekey privates are keychain-backed and go
        // with deleteAllKeychainData above plus the identity reset below.
        PrekeyBundleStore.shared.wipe()
        // Drop bulletin-board posts and tombstones (memory and disk); board
        // posts are signed with our identity key and persist for days.
        BoardStore.shared.wipe()

        // Drop any share-extension handoff staged in the app group. The normal
        // panic path clears this through AppChromeModel.onPanicWipe, but the
        // crash-recovery replay calls this method directly and would otherwise
        // let a staged envelope survive the wipe. Clearing here is idempotent
        // (it only removes the app-group key), so the double-clear is harmless.
        if let sharedDefaults = BitchatApp.sharedUserDefaults() {
            SharedContentStore(defaults: sharedDefaults).discardAll()
        }

        // Clear cached QR verification payload and pending verification state.
        VerificationService.shared.resetForPanic()
        verificationCoordinator.resetForPanic()

        // Clear autocomplete state
        autocompleteSuggestions.removeAll()
        showAutocomplete = false
        autocompleteRange = nil
        selectedAutocompleteIndex = 0

        // Clear selected private chat
        selectedPrivateChatPeer = nil

        // Clear live location/geohash session state. Persisted location state
        // was wiped above, but the running view model can still be scoped to a
        // geohash channel and hold subscriptions tied to the old Nostr identity.
        activeChannel = .mesh
        setGeoChatSubscriptionID(nil)
        setGeoDmSubscriptionID(nil)
        _ = clearGeoSamplingSubs()
        cachedGeohashIdentity = nil
        nostrKeyMapping.removeAll()
        geoDMGeohashByPeerID.removeAll()
        // Every pubkey seen in any geohash this session, with when.
        participantTracker.clear()

        // Clear read receipt tracking
        sentReadReceipts.removeAll()
        flushPersistedReadReceiptsSynchronously()
        deduplicationService.clearAll()

        // IMPORTANT: Clear Nostr-related state
        // Drop relay subscriptions, handlers, pending sends, paced ACKs, and
        // replay state. Geohash DM handlers and paced ACK closures can capture
        // pre-wipe Nostr identities, so a plain disconnect is not enough here.
        NostrTransport.sharedAckPacer.resetForPanic()
        NostrRelayManager.shared.resetForPanicWipe()
        // Clearing relay handlers stops NEW events, but a detached gift-wrap
        // decrypt spawned just before the wipe still holds a pre-wipe key and
        // ciphertext; bump the pipeline's wipe generation so its result is
        // dropped at the main-actor delivery hop instead of landing here.
        nostrCoordinator.inbound.invalidateInFlightDecrypts()
        nostrRelayManager = nil
        geohashNostrTransportStorage = nil

        // Clear Nostr identity associations
        idBridge.clearAllAssociations()

        // Wipe cached geo relay list and Arti Tor state on disk (keep unit
        // tests away from the host user's Application Support tree).
        if !TestEnvironment.isRunningTests {
            GeoRelayDirectory.shared.resetForPanic()
            TorManager.shared.wipeStateDirectoryForPanic()
        }

        // Replace the BLE identity while keeping the radio stopped. It may
        // reopen only after the durable panic transaction commits.
        if let panicTransport = meshService as? PanicResettingTransport {
            panicTransport.resetIdentityForPanic(
                currentNickname: nickname,
                restartServices: false
            )
        } else {
            meshService.setNickname(nickname)
        }

        // The wipe must finish before this security action returns. A detached
        // task could otherwise lose a race with a new capture or app exit and
        // leave pre-panic media behind.
        let panicCompleted: Bool
        do {
            try panicRecoveryOperations.wipeMedia(recoveryIntent)
            if keychainWipeCompleted {
                try panicRecoveryOperations.complete()
                panicCompleted = true
                SecureLogger.info(
                    "🗑️ Deleted all media files during panic clear",
                    category: .session
                )
            } else {
                // Do not clear either durable recovery marker. Startup must
                // retry the entire transaction before any transport restarts.
                panicCompleted = false
            }
        } catch {
            panicCompleted = false
            SecureLogger.error(
                "Panic transaction did not commit; services remain stopped: \(error)",
                category: .security
            )
        }
        panicRecoveryBlocked = !panicCompleted

        // BCH-01-013: Clear iOS app switcher snapshots. Keep tests away from
        // the host user's real cache tree just as the default media wipe does.
        #if os(iOS)
        if !TestEnvironment.isRunningTests {
            Self.clearAppSwitcherSnapshots()
        }
        #endif

        guard panicCompleted else { return false }

        if let panicTransport = meshService as? PanicResettingTransport {
            // Startup recovery reopens admission but leaves actual service
            // start to the bootstrapper immediately after this method.
            panicTransport.completePanicReset(
                restartServices: restartServices
            )
        }

        if restartServices {
            // All persistent state and media are gone. Bring each service back
            // only now, under the new identity — a panic-resetting transport
            // owns its own restart sequencing above.
            if !(meshService is PanicResettingTransport) {
                meshService.startServices()
            }

            if !TestEnvironment.isRunningTests {
                nostrRelayManager = NostrRelayManager.shared
                setupNostrMessageHandling()
            }
            panicNetworkLifecycle.restart()
        }

        // In a duress scenario "did it work?" must not be a guess — the
        // natural response to uncertainty is to trigger the wipe again.
        // The failure case surfaces separately via `panicRecoveryBlocked`.
        addMeshOnlySystemMessage(
            String(localized: "system.panic.completed", defaultValue: "all data wiped — new identity created", comment: "System message confirming a successful panic wipe")
        )

        return true
    }

    /// BCH-01-013: Clear iOS app switcher snapshots during panic mode
    /// iOS stores preview screenshots in Library/Caches/Snapshots/<bundle_id>/
    /// These could reveal sensitive information visible in the app at the time
    #if os(iOS)
    private nonisolated static func clearAppSwitcherSnapshots() {
        do {
            let cacheDir = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            let snapshotsDir = cacheDir.appendingPathComponent("Snapshots", isDirectory: true)

            // Clear all snapshots (iOS stores them in subdirectories by bundle ID and scene)
            if FileManager.default.fileExists(atPath: snapshotsDir.path) {
                let contents = try FileManager.default.contentsOfDirectory(at: snapshotsDir, includingPropertiesForKeys: nil)
                for item in contents {
                    try FileManager.default.removeItem(at: item)
                }
                SecureLogger.info("🗑️ Cleared app switcher snapshots during panic clear", category: .session)
            }
        } catch {
            SecureLogger.error("Failed to clear app switcher snapshots: \(error)", category: .session)
        }
    }
    #endif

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
        storeAuditCount += 1
        let violations = conversations.auditInvariants()
        guard violations.isEmpty else {
            for violation in violations {
                SecureLogger.error("🚨 ConversationStore invariant violated: \(violation)", category: .session)
            }
            return
        }
        let appendCount = conversations.appendCount
        if storeAuditCount == 1 || storeAuditCount.isMultiple(of: TransportConfig.conversationStoreAuditLogInterval) {
            SecureLogger.debug(
                "Store audit OK: \(conversations.conversationsByID.count) conversations, \(conversations.totalMessageCount) messages, map=\(conversations.messageIDMapCount), appends since last audit=\(appendCount - storeAuditLastAppendCount)",
                category: .session
            )
        }
        storeAuditLastAppendCount = appendCount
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

    /// Handle incoming public message
    @MainActor
    func handlePublicMessage(_ message: BitchatMessage) {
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
        if liveVoiceCoordinator.absorbFinalizedVoiceNote(message) { return }
        publicConversationCoordinator.handlePublicMessage(message)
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
