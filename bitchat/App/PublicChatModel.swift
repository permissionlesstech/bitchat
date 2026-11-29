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

    /// The active public conversation's timeline.
    var messages: [BitchatMessage] {
        _ = timelineRevision
        return activeConversation.messages
    }

    @ObservationIgnored private let conversations: ConversationStore
    @ObservationIgnored private let myPeerIDProvider: () -> PeerID?
    @ObservationIgnored private var activeConversation: Conversation
    @ObservationIgnored private var activeConversationCancellable: AnyCancellable?
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    @ObservationIgnored private(set) var isViewingNearbyMesh: Bool

    init(
        conversations: ConversationStore,
        myPeerIDProvider: @escaping () -> PeerID? = { nil }
    ) {
        let channel = conversations.activeChannel
        self.conversations = conversations
        self.myPeerIDProvider = myPeerIDProvider
        self.activeChannel = channel
        self.isViewingNearbyMesh = (channel == .mesh)
        self.activeConversation = conversations.conversation(for: ConversationID(channelID: channel))

        observeActiveConversation()
        bind()
    }

    /// Tracks whether the user is currently looking at the Nearby (`#mesh`)
    /// timeline. Switching to Nearby immediately clears any unread badge.
    func setViewingNearbyMesh(_ viewing: Bool) {
        isViewingNearbyMesh = viewing
        if viewing {
            clearUnreadMesh()
            NotificationService.shared.removeDeliveredNotifications(forThreadIdentifiers: [
                NotificationService.nearbyThreadID,
                NotificationService.meshMentionsThreadID
            ])
        }
    }

    func clearUnreadMesh() {
        guard unreadMeshMessageCount != 0 || latestUnreadMeshPreview != nil else { return }
        unreadMeshMessageCount = 0
        latestUnreadMeshPreview = nil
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
                    }
                    if id == self.activeConversation.id {
                        self.retargetActiveConversation(to: self.activeChannel)
                    }
                case .cleared(let id):
                    if id == .mesh {
                        self.clearUnreadMesh()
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

    private func recordInboundMeshMessageIfUnread(_ message: BitchatMessage) {
        guard !isViewingNearbyMesh else { return }
        guard message.sender != "system" else { return }
        if let myID = myPeerIDProvider(), message.senderPeerID == myID {
            return
        }
        guard MessageInteractionCodec.parseReaction(from: message.content) == nil else {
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
