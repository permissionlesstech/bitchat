import BitFoundation
import Combine
import Observation
import SwiftUI

/// Feature model for the active public (mesh/geohash) timeline.
///
/// Observes ONE `Conversation` object in the single-writer
/// `ConversationStore` — the active channel's — so appends to background
/// conversations (other geohashes, private chats) never invalidate it.
/// Under `@Observable`, views reading `unreadMeshMessageCount` (e.g. Chats
/// inbox banner) are completely isolated from `timelineRevision` updates,
/// and `PublicMessageListView` is isolated from unread counter resets.
@Observable
@MainActor
final class PublicChatModel {
    struct UnreadMeshPreview: Equatable {
        let sender: String
        let text: String
    }

    private(set) var activeChannel: ChannelID
    private(set) var unreadMeshMessageCount: Int = 0
    private(set) var latestUnreadMeshPreview: UnreadMeshPreview? = nil
    /// Incremented whenever the active public conversation changes so views
    /// reading `messages` re-render without invalidating observers of
    /// `unreadMeshMessageCount` or `latestUnreadMeshPreview`.
    private(set) var timelineRevision: UInt64 = 0
    /// Monotonic token incremented when a notification or deep link targets
    /// the active public timeline so an already-mounted list re-lands at bottom.
    private(set) var landingRequestToken: UInt64 = 0

    /// The active public conversation's timeline.
    var messages: [BitchatMessage] {
        _ = timelineRevision
        return activeConversation.messages
    }

    @ObservationIgnored private let conversations: ConversationStore
    @ObservationIgnored private let myPeerIDProvider: () -> PeerID?
    @ObservationIgnored private let onViewingNearbyMeshChanged: ((Bool) -> Void)?
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var lastViewedMeshTimestamp: Date?
    @ObservationIgnored private var lastPersistedMeshTimestamp: Date?
    @ObservationIgnored private var activeConversation: Conversation
    private static let meshWatermarkPersistThrottleSeconds: TimeInterval = 5.0
    @ObservationIgnored private var activeConversationCancellable: AnyCancellable?
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    @ObservationIgnored private(set) var isViewingNearbyMesh: Bool
    @ObservationIgnored private var viewingNearbyByWindow: [UUID: Bool] = [:]
    @ObservationIgnored private var activeWindowID: UUID?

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
        self.activeChannel = channel
        self.isViewingNearbyMesh = (channel == .mesh)
        self.activeConversation = conversations.conversation(for: ConversationID(channelID: channel))

        observeActiveConversation()
        bind()
    }

    /// Tracks whether the user is currently looking at the Nearby (`#mesh`)
    /// timeline. Switching to Nearby immediately clears any unread badge.
    func setViewingNearbyMesh(_ viewing: Bool, now: Date = Date()) {
        viewingNearbyByWindow.removeAll(keepingCapacity: false)
        activeWindowID = nil
        applyViewingNearbyMesh(viewing, now: now)
    }

    /// Per-window variant used by `ContentView` so multi-window scenes (e.g.
    /// macOS `WindowGroup`) reflect only the active window's Nearby tab state.
    func setViewingNearbyMesh(
        _ viewing: Bool,
        for windowID: UUID,
        isActiveWindow: Bool = true,
        now: Date = Date()
    ) {
        viewingNearbyByWindow[windowID] = viewing
        if isActiveWindow {
            activeWindowID = windowID
        } else if activeWindowID == windowID {
            activeWindowID = nil
        }
        let effectiveViewing = activeWindowID.flatMap { viewingNearbyByWindow[$0] } ?? false
        applyViewingNearbyMesh(effectiveViewing, now: now)
    }

    /// Removes a closing window from Nearby visibility tracking without
    /// clearing an active sibling window's state.
    func clearViewingNearbyMesh(for windowID: UUID, now: Date = Date()) {
        viewingNearbyByWindow.removeValue(forKey: windowID)
        if activeWindowID == windowID {
            activeWindowID = nil
        }
        let effectiveViewing = activeWindowID.flatMap { viewingNearbyByWindow[$0] } ?? false
        applyViewingNearbyMesh(effectiveViewing, now: now)
    }

    private func applyViewingNearbyMesh(_ viewing: Bool, now: Date) {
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
        conversations.$activeChannel
            .dropFirst()
            .sink { [weak self] channel in
                guard let self else { return }
                self.activeChannel = channel
                self.retargetActiveConversation(to: channel)
            }
            .store(in: &cancellables)

        conversations.changes
            .sink { [weak self] change in
                guard let self else { return }
                switch change {
                case .removed(let id):
                    if id == .mesh {
                        self.clearUnreadMesh()
                        self.lastViewedMeshTimestamp = nil
                        self.lastPersistedMeshTimestamp = nil
                    }
                    if id == self.activeConversation.id {
                        self.retargetActiveConversation(to: self.activeChannel)
                    }
                case .cleared(let id):
                    if id == .mesh {
                        self.clearUnreadMesh()
                        self.lastViewedMeshTimestamp = nil
                        self.lastPersistedMeshTimestamp = nil
                    }
                case .appended(let id, let message):
                    guard id == .mesh else { return }
                    self.recordInboundMeshMessageIfUnread(message)
                default:
                    break
                }
            }
            .store(in: &cancellables)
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

    private func retargetActiveConversation(to channel: ChannelID) {
        let conversation = conversations.conversation(for: ConversationID(channelID: channel))
        guard conversation !== activeConversation else {
            // Same object (e.g. re-selected channel): keep the existing
            // observation, but `messages` may still differ from what views
            // last rendered, so bump revision.
            timelineRevision &+= 1
            return
        }
        activeConversation = conversation
        timelineRevision &+= 1
        observeActiveConversation()
    }

    private func observeActiveConversation() {
        activeConversationCancellable = activeConversation.objectWillChange
            .sink { [weak self] _ in
                self?.timelineRevision &+= 1
            }
    }
}
