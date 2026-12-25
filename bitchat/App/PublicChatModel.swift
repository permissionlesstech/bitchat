import BitFoundation
import Combine
import Observation
import SwiftUI

/// Feature model for the active public (mesh/geohash) timeline.
///
/// Reads the single-writer `@Observable` `ConversationStore` and the active
/// channel's `@Observable` `Conversation` directly, so appends to background
/// conversations (other geohashes, private chats) never invalidate it, views
/// reading `unreadMeshMessageCount` (e.g. Chats inbox banner) are completely
/// isolated from timeline updates, and `PublicMessageListView` is isolated
/// from unread counter resets.
@Observable
@MainActor
final class PublicChatModel {
    struct UnreadMeshPreview: Equatable {
        let sender: String
        let text: String
    }

    private(set) var unreadMeshMessageCount: Int = 0
    private(set) var latestUnreadMeshPreview: UnreadMeshPreview? = nil
    /// Monotonic token incremented when a notification or deep link targets
    /// the active public timeline so an already-mounted list re-lands at bottom.
    private(set) var landingRequestToken: UInt64 = 0

    var activeChannel: ChannelID {
        conversations.activeChannel
    }

    /// Monotonic revision for the active public conversation's timeline.
    var timelineRevision: UInt64 {
        activeConversationForRead()?.timelineRevision ?? 0
    }

    /// The active public conversation's timeline.
    var messages: [BitchatMessage] {
        activeConversationForRead()?.messages ?? []
    }

    @ObservationIgnored private let conversations: ConversationStore
    @ObservationIgnored private let myPeerIDProvider: () -> PeerID?
    @ObservationIgnored private let onViewingNearbyMeshChanged: ((Bool) -> Void)?
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var lastViewedMeshTimestamp: Date?
    @ObservationIgnored private var lastPersistedMeshTimestamp: Date?
    private static let meshWatermarkPersistThrottleSeconds: TimeInterval = 5.0
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    @ObservationIgnored private(set) var isViewingNearbyMesh: Bool

    static let lastViewedMeshTimestampKey = "bitchat.publicChat.lastViewedMeshTimestamp"

    static func clearPersistedLastViewedMeshTimestamp(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: lastViewedMeshTimestampKey)
    }

    init(
        conversations: ConversationStore,
        myPeerIDProvider: @escaping () -> PeerID? = { nil },
        defaults: UserDefaults? = nil,
        onViewingNearbyMeshChanged: ((Bool) -> Void)? = nil
    ) {
        let channel = conversations.activeChannel
        self.conversations = conversations
        self.myPeerIDProvider = myPeerIDProvider
        self.onViewingNearbyMeshChanged = onViewingNearbyMeshChanged
        let resolvedDefaults: UserDefaults?
        if let defaults {
            resolvedDefaults = defaults
        } else {
            #if DEBUG
            resolvedDefaults = TestEnvironment.isRunningTests ? nil : .standard
            #else
            resolvedDefaults = .standard
            #endif
        }
        self.defaults = resolvedDefaults
        if let stored = resolvedDefaults?.object(forKey: Self.lastViewedMeshTimestampKey) as? Double, stored > 0 {
            let storedDate = Date(timeIntervalSince1970: stored)
            self.lastViewedMeshTimestamp = storedDate
            self.lastPersistedMeshTimestamp = storedDate
        } else {
            self.lastViewedMeshTimestamp = nil
            self.lastPersistedMeshTimestamp = nil
        }
        self.isViewingNearbyMesh = (channel == .mesh)
        _ = conversations.conversation(for: ConversationID(channelID: channel))

        bind()
    }

    /// Tracks whether the user is currently looking at the Nearby (`#mesh`)
    /// timeline. Switching to Nearby immediately clears any unread badge.
    func setViewingNearbyMesh(_ viewing: Bool, now: Date = Date()) {
        let wasViewing = isViewingNearbyMesh
        isViewingNearbyMesh = viewing
        onViewingNearbyMeshChanged?(viewing)
        if viewing {
            let latestMessageTime = conversations.conversationsByID[.mesh]?.messages.map(\.timestamp).max()
            let watermark = max(now, latestMessageTime ?? now)
            updateLastViewedMeshTimestamp(watermark, forcePersist: true)
            clearUnreadMesh()
            NotificationService.shared.removeDeliveredNotifications(forThreadIdentifiers: [
                NotificationService.nearbyThreadID,
                NotificationService.meshMentionsThreadID
            ])
        } else if wasViewing, let watermark = lastViewedMeshTimestamp {
            persistLastViewedMeshTimestampIfNeeded(watermark, force: true)
        }
    }

    private func updateLastViewedMeshTimestamp(_ date: Date, forcePersist: Bool = false) {
        if let existing = lastViewedMeshTimestamp, date <= existing {
            if forcePersist {
                persistLastViewedMeshTimestampIfNeeded(existing, force: true)
            }
            return
        }
        lastViewedMeshTimestamp = date
        persistLastViewedMeshTimestampIfNeeded(date, force: forcePersist)
    }

    private func persistLastViewedMeshTimestampIfNeeded(_ date: Date, force: Bool) {
        guard PrivacyModeSettings.shouldPersistPrivateHistory() else { return }
        if !force,
           let lastPersisted = lastPersistedMeshTimestamp,
           date.timeIntervalSince(lastPersisted) < Self.meshWatermarkPersistThrottleSeconds {
            return
        }
        lastPersistedMeshTimestamp = date
        defaults?.set(date.timeIntervalSince1970, forKey: Self.lastViewedMeshTimestampKey)
    }

    func clearUnreadMesh() {
        guard unreadMeshMessageCount != 0 || latestUnreadMeshPreview != nil else { return }
        unreadMeshMessageCount = 0
        latestUnreadMeshPreview = nil
    }

    func requestLanding() {
        landingRequestToken &+= 1
    }

    private func bind() {
        conversations.changes
            .sink { [weak self] change in
                guard let self else { return }
                switch change {
                case .removed(.mesh), .cleared(.mesh):
                    self.clearUnreadMesh()
                    self.lastViewedMeshTimestamp = nil
                    self.lastPersistedMeshTimestamp = nil
                case .appended(.mesh, let message):
                    self.recordInboundMeshMessageIfUnread(message)
                default:
                    break
                }
            }
            .store(in: &cancellables)
    }

    private func activeConversationForRead() -> Conversation? {
        let targetID = ConversationID(channelID: conversations.activeChannel)
        if let conversation = conversations.conversationsByID[targetID] {
            return conversation
        }
        // Conversation not yet created (e.g. post-clearAll or freshly selected
        // location channel while a DM is open): observe `conversationIDs` only
        // until it exists so the first append switches to per-conversation tracking.
        _ = conversations.conversationIDs
        return nil
    }

    private func recordInboundMeshMessageIfUnread(_ message: BitchatMessage, now: Date = Date()) {
        guard message.sender != "system" else { return }
        guard MessageInteractionCodec.parseReaction(from: message.content) == nil else {
            return
        }
        if isViewingNearbyMesh {
            updateLastViewedMeshTimestamp(max(now, message.timestamp))
            return
        }
        if let myID = myPeerIDProvider(), message.senderPeerID == myID {
            return
        }
        // Ignore previously-viewed or historical GossipSync replay messages on app restart.
        if let cutoff = lastViewedMeshTimestamp, message.timestamp <= cutoff {
            return
        }
        if now.timeIntervalSince(message.timestamp) > TransportConfig.notificationCatchUpThresholdSeconds {
            return
        }

        let preview = MessageInteractionCodec.formattedPreview(for: message.content)
        unreadMeshMessageCount += 1
        latestUnreadMeshPreview = UnreadMeshPreview(sender: message.sender, text: preview)
    }
}
