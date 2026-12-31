import BitFoundation
import Foundation
import Observation
import SwiftUI

/// Owns the composer's live text draft and autocomplete debounce task outside
/// `ContentView`, `MessageListView`, and the people/DM sheet shells.
///
/// `ContentView` holds a per-window instance via `@State` and passes it via
/// `@Environment(\.composerDraftModel)` so typing only invalidates views that
/// read `messageText` / `replyTarget` and macOS windows keep independent drafts.
@Observable
@MainActor
final class ComposerDraftModel {
    nonisolated static let resetForIdentityChangeNotification = Notification.Name("bitchat.composerDraftResetForIdentityChange")

    var messageText = ""
    var replyTarget: MessageReplyTarget?

    private var textSelectionStorage: TextSelection?

    var textSelection: TextSelection? {
        get { textSelectionStorage }
        set {
            if newValue != textSelectionStorage {
                textSelectionStorage = newValue
            }
        }
    }

    let id: UUID
    @ObservationIgnored private(set) var activeDraftKey: ComposerDraftStore.Key = .mesh
    @ObservationIgnored private var autocompleteDebounceTask: Task<Void, Never>?
    @ObservationIgnored private let autocompleteDebounceDuration: Duration
    @ObservationIgnored private nonisolated(unsafe) var resetNotificationCenter: NotificationCenter
    @ObservationIgnored private nonisolated(unsafe) var resetObserver: NSObjectProtocol?

    init(
        id: UUID = UUID(),
        autocompleteDebounceDuration: Duration = .milliseconds(150),
        notificationCenter: NotificationCenter = .default,
        identityResetSource: AnyObject? = nil
    ) {
        self.id = id
        self.autocompleteDebounceDuration = autocompleteDebounceDuration
        self.resetNotificationCenter = notificationCenter
        if let identityResetSource {
            bindIdentityChangeReset(source: identityResetSource, notificationCenter: notificationCenter)
        }
    }

    /// Scopes live composer draft clearing on identity replacement to a bound
    /// `ChatViewModel` so panic-wipe window unregistration (`setPanicPreparation(nil, id:)`)
    /// and standalone unit-test drafts are never affected by global broadcasts.
    func bindIdentityChangeReset(
        source: AnyObject?,
        notificationCenter: NotificationCenter = .default
    ) {
        if let resetObserver {
            resetNotificationCenter.removeObserver(resetObserver)
            self.resetObserver = nil
        }
        self.resetNotificationCenter = notificationCenter
        guard let source else { return }
        resetObserver = notificationCenter.addObserver(
            forName: Self.resetForIdentityChangeNotification,
            object: source,
            queue: nil
        ) { [weak self] _ in
            let resetAction: @MainActor @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                self.clearReplyTarget()
                ComposerDraftStore.clear(scope: self.id)
                self.replaceText("")
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated(resetAction)
            } else {
                Task { @MainActor in
                    resetAction()
                }
            }
        }
    }

    deinit {
        if let resetObserver {
            resetNotificationCenter.removeObserver(resetObserver)
        }
        autocompleteDebounceTask?.cancel()
        ComposerDraftStore.clear(scope: id)
    }

    func setReplyTarget(_ target: MessageReplyTarget?) {
        if replyTarget != target {
            replyTarget = target
        }
    }

    func clearReplyTarget() {
        if replyTarget != nil {
            replyTarget = nil
        }
    }

    func loadInitialDraft(for key: ComposerDraftStore.Key) {
        activeDraftKey = key
        replaceText(ComposerDraftStore.load(key, scope: id))
    }

    func switchDraft(to newKey: ComposerDraftStore.Key) {
        guard newKey != activeDraftKey else { return }
        ComposerDraftStore.save(messageText, for: activeDraftKey, scope: id)
        activeDraftKey = newKey
        clearReplyTarget()
        replaceText(ComposerDraftStore.load(newKey, scope: id))
    }

    /// Switches the draft with the selected DM. The draft and reply follow when
    /// the selection stays in one conversation: a short ID and its Noise-key ID,
    /// or a virtual Nostr account DM that the conversation layer folded into
    /// its Noise thread. `isAuthenticatedAccountHandoff` is that layer's
    /// answer. This model never matches truncated `nostr_` IDs or nicknames.
    func switchPrivateDraft(
        from previous: PeerID?,
        to peer: PeerID?,
        fingerprint: String?,
        channel: ChannelID,
        isAuthenticatedAccountHandoff: (PeerID, PeerID) -> Bool = { _, _ in false }
    ) {
        let key = ComposerDraftStore.Key.from(peerID: peer, fingerprint: fingerprint, channel: channel)
        guard key != activeDraftKey else { return }
        if case .privateChat = activeDraftKey,
           let previous, let peer,
           Self.isShortStableAlias(previous, peer) || isAuthenticatedAccountHandoff(previous, peer) {
            // A chat opened before its first handshake may still have a draft
            // under the short ID or a virtual account ID. Carry the live text,
            // caret and reply across.
            ComposerDraftStore.save("", for: activeDraftKey, scope: id)
            activeDraftKey = key
            if messageText.isEmpty {
                // Nothing to carry: show the draft saved for the new thread
                // instead of erasing it.
                replaceText(ComposerDraftStore.load(key, scope: id))
            } else {
                saveCurrentDraft()
            }
        } else {
            switchDraft(to: key)
        }
    }

    private static func isShortStableAlias(_ previous: PeerID, _ peer: PeerID) -> Bool {
        previous.prefix == .empty && peer.prefix == .empty
            && previous.toShort() == peer.toShort() && previous.isNoiseKeyHex != peer.isNoiseKeyHex
    }

    func saveCurrentDraft() {
        ComposerDraftStore.save(messageText, for: activeDraftKey, scope: id)
    }

    func replaceText(_ text: String, caretOffset: Int? = nil) {
        cancelAutocompleteDebounce()
        messageText = text
        let insertionPoint = caretOffset.flatMap {
            text.index(text.startIndex, offsetBy: max(0, $0), limitedBy: text.endIndex)
        } ?? text.endIndex
        textSelection = text.isEmpty ? nil : TextSelection(insertionPoint: insertionPoint)
    }

    /// Appends an @mention to the composer draft without overwriting existing text.
    func insertMention(_ sender: String) {
        let separator = messageText.isEmpty || messageText.hasSuffix(" ") ? "" : " "
        replaceText(messageText + separator + "@\(sender) ")
    }

    /// Ask the sender to accept the encoded message before clearing anything.
    /// A preparation failure leaves the original whitespace, caret and quoted
    /// reply intact, so retrying won't quote the same message twice.
    func takeMessageToSend(ifAcceptedBy submit: (String) -> Bool = { _ in true }) -> String? {
        guard let trimmed = messageText.trimmedOrNilIfEmpty else { return nil }
        let payload: String
        if let replyTarget, !trimmed.hasPrefix("/") {
            payload = MessageInteractionCodec.encodeReply(to: replyTarget, body: trimmed)
        } else {
            payload = trimmed
        }
        guard submit(payload) else { return nil }
        replaceText("")
        replyTarget = nil
        ComposerDraftStore.save("", for: activeDraftKey, scope: id)
        return payload
    }

    func resetForPanic() {
        clearReplyTarget()
        ComposerDraftStore.clear(scope: id)
        replaceText("")
        activeDraftKey = .mesh
    }

    func scheduleAutocompleteUpdate(
        for text: String,
        in autocompleteModel: ComposerAutocompleteModel
    ) {
        autocompleteDebounceTask?.cancel()
        autocompleteDebounceTask = nil
        // Ordinary typing without `@` can never open mention autocomplete; skip
        // spawning a debounce Task on every keystroke once this window's panel is closed.
        guard text.contains("@") || autocompleteModel.hasActiveAutocomplete(for: id) else { return }
        let cursorPosition = text.count
        let debounceDuration = autocompleteDebounceDuration
        let ownerID = id
        autocompleteDebounceTask = Task { @MainActor in
            do {
                try await Task.sleep(for: debounceDuration)
            } catch {
                return
            }
            autocompleteModel.updateAutocomplete(
                for: text,
                cursorPosition: cursorPosition,
                ownerID: ownerID
            )
        }
    }

    func cancelAutocompleteDebounce() {
        autocompleteDebounceTask?.cancel()
        autocompleteDebounceTask = nil
    }
}

/// Focused observable model for `@mention` autocomplete state.
///
/// Split out of `ConversationUIModel` so typing and cycling mention suggestions
/// only re-evaluates `ContentComposerView` instead of every `TextMessageView`
/// and `MediaMessageView` row in the timeline.
@Observable
@MainActor
final class ComposerAutocompleteModel {
    private(set) var showAutocomplete = false
    private(set) var autocompleteSuggestions: [String] = []
    private(set) var selectedAutocompleteIndex = 0
    private(set) var activeOwnerID: UUID?

    @ObservationIgnored private let chatViewModel: ChatViewModel
    @ObservationIgnored private var observations = Set<ObservationToken>()

    init(chatViewModel: ChatViewModel) {
        self.chatViewModel = chatViewModel
        self.showAutocomplete = chatViewModel.showAutocomplete
        self.autocompleteSuggestions = chatViewModel.autocompleteSuggestions
        self.selectedAutocompleteIndex = chatViewModel.selectedAutocompleteIndex

        bind()
    }

    func isShowingAutocomplete(for ownerID: UUID? = nil) -> Bool {
        guard showAutocomplete, !autocompleteSuggestions.isEmpty else { return false }
        return ownsAutocomplete(ownerID: ownerID)
    }

    func hasActiveAutocomplete(for ownerID: UUID) -> Bool {
        guard showAutocomplete || chatViewModel.showAutocomplete else { return false }
        return ownsAutocomplete(ownerID: ownerID)
    }

    func updateAutocomplete(for text: String, cursorPosition: Int, ownerID: UUID? = nil) {
        // Another window editing plain text without an `@` token must not
        // dismiss or overwrite the owning window's active mention panel.
        if let ownerID,
           let currentOwner = activeOwnerID,
           currentOwner != ownerID,
           AutocompleteService.mentionPrefix(in: text, cursorPosition: cursorPosition) == nil {
            return
        }
        chatViewModel.updateAutocomplete(for: text, cursorPosition: cursorPosition)
        if chatViewModel.showAutocomplete && !chatViewModel.autocompleteSuggestions.isEmpty {
            if activeOwnerID != ownerID {
                activeOwnerID = ownerID
            }
        } else if activeOwnerID != nil {
            activeOwnerID = nil
        }
    }

    func completeNickname(_ nickname: String, in draft: ComposerDraftModel) {
        guard ownsAutocomplete(ownerID: draft.id) else { return }
        var text = draft.messageText
        let cursor = chatViewModel.completeNickname(nickname, in: &text)
        draft.replaceText(text, caretOffset: cursor)
        if activeOwnerID != nil {
            activeOwnerID = nil
        }
    }

    /// Accept the currently highlighted mention suggestion, if any.
    func completeSelectedSuggestion(in draft: ComposerDraftModel) -> Bool {
        guard isShowingAutocomplete(for: draft.id),
              autocompleteSuggestions.indices.contains(selectedAutocompleteIndex)
        else { return false }
        completeNickname(autocompleteSuggestions[selectedAutocompleteIndex], in: draft)
        return true
    }

    /// Dismiss the mention suggestion panel without inserting (Escape).
    func dismissAutocomplete(ownerID: UUID? = nil) {
        guard ownsAutocomplete(ownerID: ownerID) else { return }
        if activeOwnerID != nil {
            activeOwnerID = nil
        }
        guard showAutocomplete || chatViewModel.showAutocomplete else { return }
        chatViewModel.showAutocomplete = false
        chatViewModel.autocompleteSuggestions = []
        chatViewModel.autocompleteRange = nil
        chatViewModel.selectedAutocompleteIndex = 0
    }

    func moveAutocompleteSelection(by delta: Int, ownerID: UUID? = nil) {
        guard isShowingAutocomplete(for: ownerID) else { return }
        let count = min(4, autocompleteSuggestions.count)
        let next = (selectedAutocompleteIndex + delta + count) % count
        chatViewModel.selectedAutocompleteIndex = next
    }

    private func ownsAutocomplete(ownerID: UUID?) -> Bool {
        guard let ownerID, let activeOwnerID else { return true }
        return activeOwnerID == ownerID
    }

    private func bind() {
        let source = chatViewModel
        ObservationToken.observe({ [weak source] in
            source?.showAutocomplete
        }) { [weak self] show in
            guard let self, let show else { return }
            if self.showAutocomplete != show {
                self.showAutocomplete = show
            }
            if !show, self.activeOwnerID != nil {
                self.activeOwnerID = nil
            }
        }
        .store(in: &observations)

        mirror({ $0.autocompleteSuggestions }, to: \.autocompleteSuggestions)
        mirror({ $0.selectedAutocompleteIndex }, to: \.selectedAutocompleteIndex)
    }

    private func mirror<Value: Equatable>(
        _ read: @escaping @MainActor (ChatViewModel) -> Value,
        to keyPath: ReferenceWritableKeyPath<ComposerAutocompleteModel, Value>
    ) {
        let source = chatViewModel
        ObservationToken.observe({ [weak source] in
            source.map(read)
        }) { [weak self] wrapped in
            guard let self, let value = wrapped, self[keyPath: keyPath] != value else { return }
            self[keyPath: keyPath] = value
        }
        .store(in: &observations)
    }
}
