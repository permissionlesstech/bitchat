import BitFoundation
import Combine
import Observation
import SwiftUI
#if os(iOS)
import UIKit
#endif

@Observable
@MainActor
final class ConversationUIModel {
    private(set) var currentNickname: String
    private(set) var canSendMediaInCurrentContext = true
    /// Voice push-to-talk is available in Nearby `#mesh`, 1:1 mesh DMs, and
    /// mesh groups (images remain disabled in groups).
    private(set) var canSendVoiceInCurrentContext = true
    private(set) var legacyPrivateMediaConsentRequest: LegacyPrivateMediaConsentRequest?
    /// Who is talking live in the public mesh channel right now (floor
    /// courtesy: the composer mic tints "busy" while someone holds the floor).
    private(set) var activeLiveVoiceTalker: String?
    /// Peer talking live in a direct message right now, if any.
    private(set) var activeDirectLiveVoiceTalker: LiveVoiceTalker?
    /// Bumped when verified fingerprints change so message rows reading
    /// `formatMessage`/`formatMessageHeader` re-render their inline verified
    /// seal without invalidating composers or headers.
    private(set) var verifiedRenderRevision: UInt64 = 0

    @ObservationIgnored private let chatViewModel: ChatViewModel
    @ObservationIgnored private let privateConversationModel: PrivateConversationModel
    @ObservationIgnored private let conversations: ConversationStore
    private var activeChannel: ChannelID
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    /// My geochat sender ID for the location channel on screen, kept with the
    /// public key it was built from. `publicKeyHex` hex-encodes on every
    /// access, too slow to repeat per row render; keying on the key itself
    /// means a geohash switch or a panic wipe (which reseeds every identity)
    /// can never leave a stale ID behind. A switch to #mesh, where no row
    /// reads it, drops it: a panic wipe always lands there, and the retired
    /// key must not stay in memory until a geochat row next renders.
    /// (Read access is internal so tests can check that.)
    @ObservationIgnored private(set) var ownGeoChatSender: (publicKey: Data, peerID: PeerID)?

    init(
        chatViewModel: ChatViewModel,
        privateConversationModel: PrivateConversationModel,
        conversations: ConversationStore
    ) {
        self.chatViewModel = chatViewModel
        self.privateConversationModel = privateConversationModel
        self.conversations = conversations
        self.activeChannel = conversations.activeChannel
        self.currentNickname = chatViewModel.nickname
        let capabilities = Self.sendCapabilities(
            selectedPeerID: privateConversationModel.selectedPeerID,
            activeChannel: conversations.activeChannel,
            isActiveGroup: { chatViewModel.isActiveGroup($0) }
        )
        self.canSendMediaInCurrentContext = capabilities.canSendMedia
        self.canSendVoiceInCurrentContext = capabilities.canSendVoice
        self.activeLiveVoiceTalker = chatViewModel.activePublicVoiceTalker
        self.activeDirectLiveVoiceTalker = chatViewModel.activeDirectVoiceTalker
        self.legacyPrivateMediaConsentRequest = chatViewModel.legacyPrivateMediaConsentRequest

        bind()
    }

    func setCurrentColorScheme(_ colorScheme: ColorScheme) {
        chatViewModel.currentColorScheme = colorScheme
    }

    func setCurrentTheme(_ theme: AppTheme) {
        chatViewModel.currentTheme = theme
    }

    /// Registers `recorder` so an identity restore or the end of a group
    /// membership can stop its captures. Pass nil to remove it.
    func setVoiceCaptureRecorder(_ recorder: VoiceRecordingViewModel?, id: UUID) {
        guard let recorder else {
            chatViewModel.setVoiceCaptureAbortHandler(nil, id: id)
            return
        }
        chatViewModel.setVoiceCaptureAbortHandler({ [weak recorder] target in
            if let target {
                recorder?.abortCaptures(for: target)
            } else {
                recorder?.panicWipe()
            }
        }, id: id)
    }

    @discardableResult
    func sendMessage(_ message: String) -> Bool {
        chatViewModel.sendMessage(message)
    }

    /// Resends a failed private message through the normal send path,
    /// removing the failed original so the re-submission replaces it
    /// instead of stacking a duplicate under the red bubble.
    func resendFailedPrivateMessage(_ message: BitchatMessage) {
        chatViewModel.removePrivateMessage(withID: message.id)
        chatViewModel.sendMessage(message.content)
    }

    func clearCurrentConversation() {
        chatViewModel.sendMessage("/clear")
    }

    func sendHug(to sender: String) {
        chatViewModel.sendMessage("/hug @\(sender)")
    }

    func sendSlap(to sender: String) {
        chatViewModel.sendMessage("/slap @\(sender)")
    }

    func block(peerID: PeerID?, displayName: String?, from target: ConversationTarget? = nil) {
        guard let displayName else { return }

        if let peerID, peerID.isGeoDM || peerID.isGeoChat {
            // A missing key mapping must not redirect Block to a matching nickname.
            guard let full = chatViewModel.fullNostrHex(forSenderPeerID: peerID) else { return }
            chatViewModel.blockGeohashUser(
                pubkeyHexLowercased: full,
                displayName: displayName,
                target: target
            )
        } else if let peerID {
            // Mesh: block the peer's stable Noise identity resolved from the
            // tapped peerID rather than re-resolving a display-name string.
            chatViewModel.blockMeshPeer(peerID: peerID, displayName: displayName)
        } else {
            chatViewModel.sendMessage("/block \(displayName)")
        }
    }

    /// Mesh counterpart of `block(peerID:displayName:)`. Resolves the unblock by
    /// the tapped peer's stable identity so the exact row is unblocked — this
    /// also works for offline peers, which the `/unblock <displayName>` command
    /// cannot resolve.
    func unblock(peerID: PeerID, displayName: String) {
        chatViewModel.unblockMeshPeer(peerID: peerID, displayName: displayName)
    }

    func getFingerprint(for peerID: PeerID) -> String? {
        chatViewModel.getFingerprint(for: peerID)
    }

    func formatMessage(_ message: BitchatMessage, colorScheme: ColorScheme, theme: AppTheme? = nil) -> AttributedString {
        readFormattedRowInputs()
        return chatViewModel.formatMessageAsText(message, colorScheme: colorScheme, theme: theme)
    }

    func formatMessageHeader(_ message: BitchatMessage, colorScheme: ColorScheme, theme: AppTheme? = nil) -> AttributedString {
        readFormattedRowInputs()
        return chatViewModel.formatMessageHeader(message, colorScheme: colorScheme, theme: theme)
    }

    func formatMessageBody(_ message: BitchatMessage, colorScheme: ColorScheme, theme: AppTheme? = nil) -> AttributedString {
        readFormattedRowInputs()
        return chatViewModel.formatMessageBody(message, colorScheme: colorScheme, theme: theme)
    }

    func formatModernSenderName(_ message: BitchatMessage, colorScheme: ColorScheme, theme: AppTheme? = nil) -> AttributedString {
        readFormattedRowInputs()
        return chatViewModel.formatModernSenderName(message, colorScheme: colorScheme, theme: theme)
    }

    /// Tracked inputs of a formatted row: the verified seal, and my nickname,
    /// which decides the mention highlight.
    private func readFormattedRowInputs() {
        _ = verifiedRenderRevision
        _ = currentNickname
    }

    func colorForSenderName(_ senderName: String, isDark: Bool) -> Color {
        chatViewModel.colorForSenderName(senderName, isDark: isDark)
    }

    func mediaAttachment(for message: BitchatMessage) -> BitchatMessage.Media? {
        // The model loads from outgoing/ exactly when the row's sender equals
        // the name it is given. Ask with the row's own sender first: text rows,
        // most of the timeline, stop here without an identity check per render.
        guard let outgoing = message.mediaAttachment(for: message.sender) else { return nil }
        if isSentByCurrentUser(message) { return outgoing }
        // Not mine by identity: a name the sender can never equal (one
        // character longer) loads it from incoming/, so a namesake's file
        // resolves there while my send from before a rename stays outgoing.
        return message.mediaAttachment(for: message.sender + "\u{0}")
    }

    func isSelfSender(peerID: PeerID?, displayName: String?) -> Bool {
        chatViewModel.isSelfSender(peerID: peerID, displayName: displayName)
    }

    /// Whether this device wrote the row, by the sender ID it carries (see
    /// `BitchatMessage.isOwn`), never by its display name: a namesake, an
    /// `anon#xxxx` stranger next to a reader named "anon", and my own rows
    /// from before a rename are all told apart correctly.
    func isSentByCurrentUser(_ message: BitchatMessage) -> Bool {
        message.isOwn(
            myPeerID: chatViewModel.meshService.myPeerID,
            myGeoChatPeerID: ownGeoChatPeerID()
        )
    }

    func isMediaMessageFromCurrentUser(_ message: BitchatMessage) -> Bool {
        isSentByCurrentUser(message)
    }

    /// Whether an outgoing message row should render its delivery-status glyph.
    /// Group chats are fire-and-flood with no per-member delivery/read ACKs in
    /// v1, so a bare `.sent` checkmark would stay permanently stuck and mislead
    /// readers; only actionable states (sending, progress, failure) surface there.
    func showsDeliveryStatus(for message: BitchatMessage, status: DeliveryStatus) -> Bool {
        guard message.isPrivate,
              isSentByCurrentUser(message),
              status != .notSentYet else {
            return false
        }
        if chatViewModel.selectedPrivateChatPeer?.isGroup == true {
            switch status {
            case .sending, .partiallyDelivered, .failed:
                return true
            case .notSentYet, .sent, .carried, .delivered, .read:
                return false
            }
        }
        return true
    }

    /// Whether a row shows the verified seal before the sender name. Only
    /// group chats show it: a group holds many senders, so its header cannot
    /// say who is verified. A 1:1 chat shows verification in its header, and
    /// a public row gets the formatter's inline ✓.
    func showsVerifiedSeal(for message: BitchatMessage, in privatePeer: PeerID?) -> Bool {
        _ = verifiedRenderRevision
        guard let privatePeer, privatePeer.isGroup,
              message.sender != "system",
              !isSentByCurrentUser(message),
              let peerID = message.senderPeerID,
              let fingerprint = groupMemberFingerprint(for: peerID, in: privatePeer) else { return false }
        return chatViewModel.peerIdentityStore.isVerified(fingerprint)
    }

    /// A group row holds only the first 16 characters of the sender's
    /// fingerprint. The saved roster has the full value, also when the sender
    /// is offline. A sender who left the group needs a live lookup.
    private func groupMemberFingerprint(for peerID: PeerID, in group: PeerID) -> String? {
        let member = chatViewModel.groupStore.group(for: group)?.members.first {
            $0.fingerprint.prefix(16) == peerID.id
        }
        return member?.fingerprint ?? chatViewModel.getFingerprint(for: peerID)
    }

    /// My geochat sender ID in the location channel on screen (nil on #mesh),
    /// memoized in `ownGeoChatSender`.
    private func ownGeoChatPeerID() -> PeerID? {
        // The store's channel, not the mirrored `activeChannel`, which trails
        // a switch by a runloop turn.
        guard case .location(let channel) = conversations.activeChannel,
              let identity = chatViewModel.geohashIdentity(for: channel.geohash)
        else { return nil }
        if let cached = ownGeoChatSender, cached.publicKey == identity.publicKey {
            return cached.peerID
        }
        let peerID = PeerID(nostr: identity.publicKeyHex)
        ownGeoChatSender = (identity.publicKey, peerID)
        return peerID
    }

    func senderDisplayName(for peerID: PeerID, fallbackMessages: [BitchatMessage]) -> String? {
        if peerID.isGeoDM || peerID.isGeoChat {
            return chatViewModel.geohashDisplayName(for: peerID)
        }
        if let nickname = chatViewModel.meshService.peerNickname(peerID: peerID) {
            return nickname
        }
        return fallbackMessages.last(where: { $0.senderPeerID == peerID && $0.sender != "system" })?.sender
    }

    #if os(iOS)
    func processSelectedImage(_ image: UIImage?, destination: MediaDestination? = nil) {
        chatViewModel.processThenSendImage(image, destination: destination)
    }
    #endif

    func processSelectedImage(from url: URL?, destination: MediaDestination? = nil) {
        #if os(macOS)
        chatViewModel.processThenSendImage(from: url, destination: destination)
        #endif
    }

    func sendVoiceNote(at url: URL, target: VoiceNoteTarget? = nil) {
        chatViewModel.sendVoiceNote(at: url, target: target)
    }

    func resolveLegacyPrivateMediaConsent(requestID: UUID, approved: Bool) {
        chatViewModel.resolveLegacyPrivateMediaConsent(
            requestID: requestID,
            approved: approved
        )
    }

    /// Capture backend for the mic gesture: live PTT when `target` (or the
    /// active conversation when `target` is nil) can hear it now, classic
    /// voice note otherwise.
    func makeVoiceCaptureSession(for target: VoiceNoteTarget? = nil) -> VoiceCaptureSession {
        chatViewModel.makeVoiceCaptureSession(for: target)
    }

    /// Whether this message is a live voice burst still streaming in.
    func isLiveVoiceMessage(_ message: BitchatMessage) -> Bool {
        chatViewModel.liveVoiceCoordinator.isLiveVoiceMessage(message)
    }

    /// Availability of live push-to-talk for the currently active conversation.
    func currentLiveVoiceAvailability() -> ChatViewModel.LiveVoiceAvailability {
        _ = activeChannel
        _ = privateConversationModel.selectedPeerID
        _ = privateConversationModel.selectedHeaderState
        return chatViewModel.currentLiveVoiceAvailability()
    }

    var canStreamLiveVoiceNow: Bool {
        switch currentLiveVoiceAvailability() {
        case .liveReadyPublic, .liveReadyDM, .liveReadyGroup:
            return true
        case .disabledByUser, .dmHandshaking, .dmOutOfRadioRange, .groupNoReachableMembers, .unsupported:
            return false
        }
    }

    /// Name of the active live talker in whichever conversation is currently
    /// open (public `#mesh`, the selected DM, or the selected group), or `nil`
    /// if nobody is talking.
    func activeTalkerInCurrentContext(selectedPeerID: PeerID?) -> String? {
        if let selectedPeerID {
            guard let direct = activeDirectLiveVoiceTalker else { return nil }
            if selectedPeerID.isGroup {
                return direct.peerID == selectedPeerID ? direct.nickname : nil
            }
            guard direct.peerID.toShort() == selectedPeerID.toShort() else {
                return nil
            }
            return direct.nickname
        }
        guard activeChannel == .mesh else { return nil }
        return activeLiveVoiceTalker
    }

    /// Stops active live speaker playback immediately without disabling live capture.
    func muteActiveLiveVoicePlayback() {
        chatViewModel.liveVoiceCoordinator.muteActivePlayback()
    }

    func cancelMediaSend(messageID: String) {
        chatViewModel.cancelMediaSend(messageID: messageID)
    }

    func deleteMediaMessage(messageID: String) {
        chatViewModel.deleteMediaMessage(messageID: messageID)
    }

    private func bind() {
        // Every message row observes this model, so each republish re-renders
        // all of them: forward only real changes, never a re-sent equal value.
        chatViewModel.nicknamePublisher
            .removeDuplicates(by: { $0.utf8.elementsEqual($1.utf8) })
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                guard let self, !self.currentNickname.utf8.elementsEqual(value.utf8) else { return }
                self.currentNickname = value
            }
            .store(in: &cancellables)

        chatViewModel.$activePublicVoiceTalker
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                guard let self, self.activeLiveVoiceTalker != value else { return }
                self.activeLiveVoiceTalker = value
            }
            .store(in: &cancellables)

        chatViewModel.$activeDirectVoiceTalker
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                guard let self, self.activeDirectLiveVoiceTalker != value else { return }
                self.activeDirectLiveVoiceTalker = value
            }
            .store(in: &cancellables)

        chatViewModel.$legacyPrivateMediaConsentRequest
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                guard let self, self.legacyPrivateMediaConsentRequest != value else { return }
                self.legacyPrivateMediaConsentRequest = value
            }
            .store(in: &cancellables)

        conversations.$activeChannel
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] channel in
                self?.activeChannel = channel
                if channel == .mesh {
                    self?.ownGeoChatSender = nil
                }
                self?.refreshComputedState()
            }
            .store(in: &cancellables)

        conversations.$selectedPrivatePeerID
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshComputedState()
            }
            .store(in: &cancellables)

        chatViewModel.groupStore.$groups
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshComputedState()
            }
            .store(in: &cancellables)

        // Verify/unverify while a public timeline is open must repaint
        // existing rows so the inline verified checkmark updates immediately.
        chatViewModel.peerIdentityStore.$verifiedFingerprints
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.verifiedRenderRevision &+= 1
            }
            .store(in: &cancellables)
    }

    private static func sendCapabilities(
        selectedPeerID: PeerID?,
        activeChannel: ChannelID,
        isActiveGroup: (PeerID) -> Bool
    ) -> (canSendMedia: Bool, canSendVoice: Bool) {
        if let selectedPeerID {
            // Image transfer is not wired for groups in v1; live voice PTT is
            // available only while this device is an active group member.
            let canSendMedia = !(selectedPeerID.isGeoDM || selectedPeerID.isGeoChat || selectedPeerID.isGroup)
            let canSendVoice = selectedPeerID.isGroup
                ? isActiveGroup(selectedPeerID)
                : !(selectedPeerID.isGeoDM || selectedPeerID.isGeoChat)
            return (canSendMedia, canSendVoice)
        }
        switch activeChannel {
        case .mesh:
            return (true, true)
        case .location:
            return (false, false)
        }
    }

    private func refreshComputedState() {
        let capabilities = Self.sendCapabilities(
            selectedPeerID: privateConversationModel.selectedPeerID,
            activeChannel: activeChannel,
            isActiveGroup: { chatViewModel.isActiveGroup($0) }
        )
        // Every write republishes to every message row, and most triggers
        // (each peer, favorite or status refresh of the selection) leave the
        // value as it was.
        if canSendMediaInCurrentContext != capabilities.canSendMedia {
            canSendMediaInCurrentContext = capabilities.canSendMedia
        }
        if canSendVoiceInCurrentContext != capabilities.canSendVoice {
            canSendVoiceInCurrentContext = capabilities.canSendVoice
        }
    }
}
