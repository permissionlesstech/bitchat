import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Direction-aware horizontal slide-to-cancel math shared by the inline mic
/// composer and the Walkie-Talkie pad so dragging toward the cancel cue
/// (left in LTR, right in RTL) behaves symmetrically across all locales.
enum VoiceSlideCancelGesture {
    static let composerCancelThreshold: CGFloat = 68
    static let walkieCancelThreshold: CGFloat = 72

    /// Returns a signed horizontal translation where negative values always
    /// point toward the cancel cue (left in LTR, right in RTL).
    static func signedCancelTranslation(
        translationWidth: CGFloat,
        layoutDirection: LayoutDirection
    ) -> CGFloat {
        layoutDirection == .rightToLeft ? -translationWidth : translationWidth
    }

    static func shouldCancel(
        translationWidth: CGFloat,
        threshold: CGFloat,
        layoutDirection: LayoutDirection
    ) -> Bool {
        signedCancelTranslation(
            translationWidth: translationWidth,
            layoutDirection: layoutDirection
        ) <= -abs(threshold)
    }

    /// Returns a damped physical X offset that follows the finger toward the
    /// cancel cue (negative in LTR, positive in RTL) without drifting opposite.
    static func visualDragOffsetX(
        translationWidth: CGFloat,
        damping: CGFloat,
        maxMagnitude: CGFloat,
        layoutDirection: LayoutDirection
    ) -> CGFloat {
        let signed = min(
            0,
            signedCancelTranslation(
                translationWidth: translationWidth,
                layoutDirection: layoutDirection
            )
        )
        let damped = max(-abs(maxMagnitude), signed * damping)
        return layoutDirection == .rightToLeft ? -damped : damped
    }

    /// Mirrors a directional left-arrow glyph (`←`) to `→` in RTL so one-handed
    /// slide-to-cancel prompts point in the actual drag direction.
    static func directionalHint(_ text: String, layoutDirection: LayoutDirection) -> String {
        guard layoutDirection == .rightToLeft else { return text }
        return text.replacingOccurrences(of: "←", with: "→")
    }
}

struct ContentComposerView: View {
    @Environment(ConversationUIModel.self) private var conversationUIModel
    @Environment(ComposerAutocompleteModel.self) private var autocompleteModel
    @Environment(PrivateConversationModel.self) private var privateConversationModel
    @Environment(LocationChannelsModel.self) private var locationChannelsModel
    @Environment(\.appViewServices) private var viewServices
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var theme
    @Environment(\.layoutDirection) private var layoutDirection
    @ThemedPalette private var palette

    private var bridgeService: BridgeService { viewServices.bridgeService }
    private var pttPreferences: PTTPreferences { viewServices.pttPreferences }

    @Bindable var draftModel: ComposerDraftModel
    var isTextFieldFocused: FocusState<Bool>.Binding
    var voiceRecordingVM: VoiceRecordingViewModel

    let onSendMessage: () -> Void
    @Binding var mediaPickerMode: MediaPickerMode?

    @State private var isSlideCanceling = false
    @State private var micDragOffsetX: CGFloat = 0
    @State private var micOwnerID = UUID()
    @State private var pressStartedHold = false
    @State private var pressFinishedNormally = false
    @GestureState private var isMicPressed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if autocompleteModel.isShowingAutocomplete(for: draftModel.id) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(autocompleteModel.autocompleteSuggestions.prefix(4).enumerated()), id: \.element) { index, suggestion in
                        Button(action: {
                            autocompleteModel.completeNickname(suggestion, in: draftModel)
                        }) {
                            HStack {
                                Text(suggestion)
                                    .bitchatFont(size: 11)
                                    .foregroundColor(palette.primary)
                                    .fontWeight(.medium)
                                Spacer()
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                index == autocompleteModel.selectedAutocompleteIndex
                                    ? palette.secondary.opacity(0.15)
                                    : Color.clear
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .themedOverlayPanel()
                .padding(.horizontal, 12)
            }

            if !draftModel.isCommandSuggestionsDismissed && draftModel.messageText.hasPrefix("/") {
                CommandSuggestionsView(
                    messageText: Binding(
                        get: { draftModel.messageText },
                        set: { draftModel.replaceText($0) }
                    ),
                    selectedIndex: draftModel.selectedCommandSuggestionIndex
                )
            }

            if let talker = activeTalkerInCurrentContext {
                liveTalkerBanner(nickname: talker)
            }

            if voiceRecordingVM.state.isActive {
                recordingIndicator
            } else if let hint = voiceRecordingVM.briefHint {
                briefVoiceHintPill(hint)
            }

            if let reply = draftModel.replyTarget {
                replyBanner(for: reply)
            }

            HStack(alignment: .center, spacing: 4) {
                // Subscribe `body` to focus changes while keeping a live focus closure for the macOS monitor.
                let _ = isComposerFocused
                messageTextField
                .textFieldStyle(.plain)
                .bitchatFont(size: 15)
                .foregroundColor(palette.primary)
                #if os(iOS)
                .textInputAutocapitalization(.sentences)
                #endif
                .submitLabel(.send)
                .modifier(AutocompleteKeyboardNavigationModifier(
                    isFocused: { isTextFieldFocused.wrappedValue },
                    isActive: {
                        mentionSuggestionsAreActive || commandSuggestionsAreActive
                    },
                    onMove: { delta in
                        if mentionSuggestionsAreActive {
                            autocompleteModel.moveAutocompleteSelection(by: delta, ownerID: draftModel.id)
                        } else {
                            draftModel.moveCommandSuggestionSelection(
                                by: delta,
                                isGeoPublic: isGeoPublicContext,
                                isGeoDM: isGeoDMContext
                            )
                        }
                    },
                    onAccept: { key in
                        if mentionSuggestionsAreActive {
                            return autocompleteModel.completeSelectedSuggestion(in: draftModel)
                        }
                        return draftModel.acceptSelectedCommandSuggestion(
                            key: key,
                            isGeoPublic: isGeoPublicContext,
                            isGeoDM: isGeoDMContext
                        )
                    },
                    onDismiss: {
                        if mentionSuggestionsAreActive {
                            autocompleteModel.dismissAutocomplete(ownerID: draftModel.id)
                        } else {
                            draftModel.dismissCommandSuggestions(
                                isGeoPublic: isGeoPublicContext,
                                isGeoDM: isGeoDMContext
                            )
                        }
                    }
                ))
                // Return completes an open suggestion instead of sending.
                // Exact command matches skip completion so commands like /clear send immediately.
                .onSubmit {
                    if autocompleteModel.completeSelectedSuggestion(in: draftModel) {
                        isTextFieldFocused.wrappedValue = true
                        return
                    }
                    if draftModel.acceptSelectedCommandSuggestion(
                        key: .returnKey,
                        isFocused: true,
                        isGeoPublic: isGeoPublicContext,
                        isGeoDM: isGeoDMContext
                    ) {
                        isTextFieldFocused.wrappedValue = true
                        return
                    }
                    onSendMessage()
                    // Only the return-key path: it steals focus on iOS, so
                    // every message would cost a tap to reopen the keyboard.
                    // The send button must not reopen a deliberately
                    // dismissed keyboard, so it stays out of this.
                    isTextFieldFocused.wrappedValue = true
                }
                .padding(.vertical, theme.usesGlassChrome ? 8 : 4)
                .padding(.horizontal, theme.usesGlassChrome ? 8 : 6)
                .themedInputBackground()
                .modifier(FocusEffectDisabledModifier())
                .frame(maxWidth: .infinity, alignment: .leading)
                .onChange(of: draftModel.messageText) { _, newValue in
                    draftModel.scheduleAutocompleteUpdate(for: newValue, in: autocompleteModel)
                }
                .accessibilityIdentifier("bitchat.composer.input")

                HStack(alignment: .center, spacing: 4) {
                    if showsNearbyOnlyToggle {
                        nearbyOnlyToggle
                    }

                    if conversationUIModel.canSendMediaInCurrentContext {
                        attachmentButton
                    }

                    sendOrMicButton
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .themedChromePanel(edge: .bottom)
        .onDisappear {
            draftModel.cancelAutocompleteDebounce()
            autocompleteModel.dismissAutocomplete(ownerID: draftModel.id)
        }
    }
}

extension ContentComposerView {
    static func shouldDisableAutocorrection(
        for text: String,
        at insertionPoint: String.Index? = nil,
        isPrivacyAutocorrectionDisabled: Bool = false
    ) -> Bool {
        if isPrivacyAutocorrectionDisabled {
            return true
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/") {
            return true
        }

        let prefix = text[..<(insertionPoint ?? text.endIndex)]
        let reversedToken = prefix.reversed().prefix { !$0.isWhitespace }
        let token = String(reversedToken.reversed())

        if AutocompleteService.mentionPrefix(in: token, cursorPosition: token.count) != nil {
            return true
        }

        guard let hashIndex = token.lastIndex(of: "#") else { return false }
        let suffix = token[token.index(after: hashIndex)...]
        if hashIndex == token.startIndex {
            return suffix.isEmpty || Geohash.isValidGeohash(String(suffix))
        }

        // A nickname can end with a four-digit hexadecimal discriminator.
        guard suffix.count <= 4, suffix.allSatisfy(\.isHexDigit) else { return false }
        let nicknameEnd = token.distance(from: token.startIndex, to: hashIndex)
        return AutocompleteService.mentionPrefix(in: token, cursorPosition: nicknameEnd)?.isEmpty == false
    }

    @MainActor
    static func activeCancelOwner(
        in voiceRecordingVM: VoiceRecordingViewModel,
        micOwnerID: UUID
    ) -> AnyHashable? {
        if voiceRecordingVM.isOwned(by: micOwnerID) {
            return micOwnerID
        }
        if voiceRecordingVM.isOwned(by: WalkieTalkieOwner.pad) {
            return WalkieTalkieOwner.pad
        }
        return nil
    }
}

private struct ComposerTextField: View {
    @Bindable var draftModel: ComposerDraftModel
    let prompt: Text
    var focus: FocusState<Bool>.Binding
    let isPrivacyAutocorrectionDisabled: Bool

    var body: some View {
        let text = draftModel.messageText
        TextField("", text: $draftModel.messageText, selection: $draftModel.textSelection, prompt: prompt)
            .focused(focus)
            .accessibilityIdentifier("bitchat.composer.input")
            .privacyAutocorrectionDisabled(
                ContentComposerView.shouldDisableAutocorrection(
                    for: text,
                    at: insertionPoint(in: text),
                    isPrivacyAutocorrectionDisabled: isPrivacyAutocorrectionDisabled
                )
            )
    }

    private func insertionPoint(in text: String) -> String.Index? {
        guard let selection = draftModel.textSelection, case let .selection(range) = selection.indices else { return nil }
        let index = range.lowerBound
        guard index >= text.startIndex, index <= text.endIndex else { return nil }
        return index.samePosition(in: text)
    }
}

private extension ContentComposerView {
    var isComposerFocused: Bool {
        isTextFieldFocused.wrappedValue
    }

    var isGeoPublicContext: Bool {
        locationChannelsModel.selectedChannel.isLocation
    }

    var isGeoDMContext: Bool {
        privateConversationModel.selectedPeerID?.isGeoDM == true
    }

    var mentionSuggestionsAreActive: Bool {
        autocompleteModel.isShowingAutocomplete(for: draftModel.id)
    }

    var commandSuggestionsAreActive: Bool {
        draftModel.isCommandSuggestionsKeyboardActive(
            isGeoPublic: isGeoPublicContext,
            isGeoDM: isGeoDMContext
        )
    }

    var isRAMOnlyConversation: Bool {
        guard let peerID = privateConversationModel.selectedPeerID else { return false }
        return !privateConversationModel.allowsEncryptedMediaDiskCache(for: peerID)
    }

    @ViewBuilder
    var messageTextField: some View {
        let prompt = Text(placeholderText).foregroundColor(palette.secondary.opacity(0.6))
        ComposerTextField(
            draftModel: draftModel,
            prompt: prompt,
            focus: isTextFieldFocused,
            isPrivacyAutocorrectionDisabled: isRAMOnlyConversation
        )
    }

    /// Static localized strings hoisted out of `body` so each keystroke in the
    /// composer doesn't perform repeated bundle lookups.
    enum Strings {
        static let nearbyOnlyOnA11y = String(localized: "content.accessibility.nearby_only_on", defaultValue: "Nearby only: messages stay within radio range", comment: "Accessibility label for the compose scope toggle when messages stay local")
        static let nearbyOnlyOffA11y = String(localized: "content.accessibility.nearby_only_off", defaultValue: "Bridged: messages also reach people across the bridge", comment: "Accessibility label for the compose scope toggle when messages cross the mesh bridge")
        static let nearbyOnlyOnHelp = String(localized: "content.composer.nearby_only_on", defaultValue: "Nearby only — this message won't cross the bridge", comment: "Tooltip for the compose scope toggle when messages stay local")
        static let nearbyOnlyOffHelp = String(localized: "content.composer.nearby_only_off", defaultValue: "Bridged — reaches people beyond radio range in this area", comment: "Tooltip for the compose scope toggle when messages cross the mesh bridge")
        static let placeholderMesh = String(localized: "content.input.placeholder.mesh", comment: "Composer placeholder for the public mesh channel")
        static let placeholderPrivateFormat = String(localized: "content.input.placeholder.private", comment: "Composer placeholder inside a private chat, naming the conversation partner")
        static let placeholderLocationFormat = String(localized: "content.input.placeholder.location", comment: "Composer placeholder for a public geohash channel, naming it")
        static let cancel = String(localized: "common.cancel", comment: "Cancel action in the voice recording HUD")
        #if os(iOS)
        static let attachPhoto = String(localized: "content.accessibility.attach_photo", comment: "Accessibility label for the photo attachment button")
        static let attachPhotoHint = String(localized: "content.accessibility.attach_photo_hint", comment: "Accessibility hint explaining the attachment button opens the photo library")
        #else
        static let choosePhoto = String(localized: "content.accessibility.choose_photo", comment: "Accessibility label for the macOS photo picker button")
        #endif
        static let recordVoice = String(localized: "content.accessibility.record_voice_note", comment: "Accessibility label for the voice note button")
        static let recording = String(localized: "content.accessibility.recording", comment: "Accessibility value announced while a voice note is recording")
        static let someoneSpeakingFormat = String(localized: "content.accessibility.someone_speaking", comment: "Accessibility value on the mic button naming who is talking live in the public channel")
        static let recordVoiceHint = String(localized: "content.accessibility.record_voice_hint", comment: "Accessibility hint explaining double-tap toggles voice recording")
        static let sendMessage = String(localized: "content.accessibility.send_message", comment: "Accessibility label for the send message button")
        static let sendHintReady = String(localized: "content.accessibility.send_hint_ready", comment: "Hint prompting the user to send the message")
        static let sendHintEmpty = String(localized: "content.accessibility.send_hint_empty", comment: "Hint prompting the user to enter a message")
    }

    /// The nearby-only scope toggle appears only where it means something:
    /// the public mesh channel with the bridge on.
    var showsNearbyOnlyToggle: Bool {
        guard bridgeService.isEnabled,
              privateConversationModel.selectedHeaderState == nil,
              case .mesh = locationChannelsModel.selectedChannel else {
            return false
        }
        return true
    }

    /// Scope control for outgoing messages: bridged (default, crosses to
    /// other islands in this area) vs nearby-only (radio range, no internet
    /// copy exists for any gateway to carry).
    var nearbyOnlyToggle: some View {
        Button(action: { bridgeService.nearbyOnly.toggle() }) {
            Image(systemName: bridgeService.nearbyOnly ? "antenna.radiowaves.left.and.right" : "network")
                .font(.bitchatSystem(size: 16))
                .foregroundColor(bridgeService.nearbyOnly ? palette.secondary : Color.cyan.opacity(0.9))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(bridgeService.nearbyOnly ? Strings.nearbyOnlyOnA11y : Strings.nearbyOnlyOffA11y)
        .accessibilityIdentifier("bitchat.composer.nearby_only")
        .help(bridgeService.nearbyOnly ? Strings.nearbyOnlyOnHelp : Strings.nearbyOnlyOffHelp)
    }

    /// States where a message will land: the DM partner's name for private
    /// chats, the channel (and its public nature) otherwise — so a stressed
    /// user never has to guess who can read what they're typing.
    var placeholderText: String {
        if let header = privateConversationModel.selectedHeaderState {
            // Geohash-DM ("#geohash/@name") and group ("#Name (n)") display
            // names already carry their own prefix, so only 1:1 mesh nicknames
            // get an "@" prefix.
            let isGeoDM = privateConversationModel.selectedPeerID?.isGeoDM == true
            let target = (isGeoDM || header.isGroupConversation) ? header.displayName : "@\(header.displayName)"
            return String(format: Strings.placeholderPrivateFormat, locale: .current, target)
        }
        switch locationChannelsModel.selectedChannel {
        case .mesh:
            return Strings.placeholderMesh
        case .location(let channel):
            return String(format: Strings.placeholderLocationFormat, locale: .current, channel.geohash)
        }
    }

    func replyBanner(for target: MessageReplyTarget) -> some View {
        let senderTint = conversationUIModel.colorForSenderName(
            target.sender,
            isDark: colorScheme == .dark
        )
        return HStack(spacing: 8) {
            Capsule()
                .fill(senderTint)
                .frame(width: 3, height: 28)

            VStack(alignment: .leading, spacing: 1) {
                Text(
                    String(
                        format: String(localized: "composer.replying_to", defaultValue: "Replying to @%@", comment: "Header label in the reply preview banner above the composer"),
                        locale: .current,
                        target.sender
                    )
                )
                .bitchatFont(size: 11, weight: .semibold)
                .foregroundColor(senderTint)
                .lineLimit(1)

                Text(verbatim: target.snippet)
                    .bitchatFont(size: 12)
                    .foregroundColor(palette.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .accessibilityIdentifier("reply-banner-\(target.messageID)")

            Spacer(minLength: 4)

            Button {
                draftModel.clearReplyTarget()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.bitchatSystem(size: 16))
                    .foregroundColor(palette.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "composer.reply.cancel", defaultValue: "Cancel reply", comment: "Button to cancel replying to a message"))
            .accessibilityIdentifier("bitchat.composer.reply_cancel")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous)
                .stroke(palette.cardBorder, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
        .padding(.horizontal, 4)
    }

    var activeTalkerInCurrentContext: String? {
        conversationUIModel.activeTalkerInCurrentContext(
            selectedPeerID: privateConversationModel.selectedPeerID
        )
    }

    var isLiveVoiceReadyNow: Bool {
        pttPreferences.liveVoiceEnabled && conversationUIModel.canStreamLiveVoiceNow
    }

    func liveTalkerBanner(nickname: String) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color.red)
                .frame(width: 8, height: 8)
                .modifier(PulsingOpacityModifier(active: true))

            Text(
                String(
                    format: String(
                        localized: "walkie.banner.speaking",
                        defaultValue: "@%@ is talking live",
                        comment: "Banner above the composer announcing who is streaming live voice right now"
                    ),
                    locale: .current,
                    nickname
                )
            )
            .bitchatFont(size: 12, weight: .semibold)
            .foregroundColor(palette.primary)
            .lineLimit(1)

            Spacer(minLength: 4)

            Button {
                pttPreferences.toggleAutoListenMuted()
                if pttPreferences.isAutoListenMuted {
                    conversationUIModel.muteActiveLiveVoicePlayback()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: pttPreferences.isAutoListenMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.bitchatSystem(size: 11, weight: .semibold))
                    Text(
                        pttPreferences.isAutoListenMuted
                        ? String(localized: "walkie.action.muted", defaultValue: "Muted", comment: "Label when live voice speaker autoplay is muted")
                        : String(localized: "walkie.action.mute", defaultValue: "Mute", comment: "Button to mute live voice speaker playback")
                    )
                    .bitchatFont(size: 11, weight: .semibold)
                }
                .foregroundColor(pttPreferences.isAutoListenMuted ? palette.secondary : Color.red)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    Capsule().fill(
                        pttPreferences.isAutoListenMuted
                        ? palette.secondary.opacity(0.14)
                        : Color.red.opacity(0.14)
                    )
                )
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.red.opacity(0.1))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.red.opacity(0.25), lineWidth: 1)
        )
    }

    func briefVoiceHintPill(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: isLiveVoiceReadyNow ? "dot.radiowaves.left.and.right" : "mic.fill")
                .font(.bitchatSystem(size: 11, weight: .semibold))
                .foregroundColor(composerAccentColor)
            Text(verbatim: message)
                .bitchatFont(size: 12, weight: .medium)
                .foregroundColor(palette.primary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            Capsule().fill(palette.cardBackground)
        )
        .overlay(
            Capsule().stroke(palette.cardBorder, lineWidth: 1)
        )
        .frame(maxWidth: .infinity, alignment: .trailing)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    var recordingIndicator: some View {
        let tint: Color = isSlideCanceling ? .orange : .red
        return HStack(spacing: 10) {
            Image(systemName: isSlideCanceling ? "trash.fill" : (voiceRecordingVM.isLiveStreaming ? "dot.radiowaves.left.and.right" : "waveform.circle.fill"))
                .foregroundColor(tint)
                .font(.bitchatSystem(size: 20))
                .modifier(PulsingOpacityModifier(active: voiceRecordingVM.isLiveStreaming && !isSlideCanceling))
            if isSlideCanceling {
                Text(
                    String(
                        localized: "walkie.hud.release_to_cancel",
                        defaultValue: "Release to cancel",
                        comment: "Recording HUD prompt when user has slid left past the cancel threshold"
                    )
                )
                .bitchatFont(size: 13, weight: .bold)
                .foregroundColor(.orange)
            } else {
                TimelineView(.periodic(from: .now, by: 0.05)) { context in
                    // Live streaming means audio is heard as you speak — the HUD
                    // must make that unmistakable, not just show a timer.
                    if voiceRecordingVM.isLiveStreaming {
                        Text(String(
                            format: String(localized: "live %@", defaultValue: "live %@", comment: "Recording HUD label while a voice message streams live to the recipient"),
                            locale: .current,
                            voiceRecordingVM.formattedDuration(for: context.date)
                        ))
                        .bitchatFont(size: 13, weight: .bold)
                        .foregroundColor(.red)
                    } else {
                        Text(String(
                            format: String(localized: "recording %@", defaultValue: "recording %@", comment: "Voice note recording duration indicator"),
                            locale: .current,
                            voiceRecordingVM.formattedDuration(for: context.date)
                        ))
                        .bitchatFont(size: 13)
                        .foregroundColor(.red)
                    }
                }
            }
            Spacer(minLength: 4)
            let cancelOwner = Self.activeCancelOwner(in: voiceRecordingVM, micOwnerID: micOwnerID)
            if !isSlideCanceling && voiceRecordingVM.isOwned(by: micOwnerID) {
                Text(
                    verbatim: VoiceSlideCancelGesture.directionalHint(
                        String(
                            localized: "walkie.hud.slide_to_cancel",
                            defaultValue: "← Slide to cancel",
                            comment: "Subtle hint inside the recording HUD showing one-handed slide-to-cancel"
                        ),
                        layoutDirection: layoutDirection
                    )
                )
                .bitchatFont(size: 11)
                .foregroundColor(palette.secondary)
                .lineLimit(1)
            }
            if let cancelOwner {
                Button(action: { voiceRecordingVM.cancel(owner: cancelOwner) }) {
                    Label(Strings.cancel, systemImage: "xmark.circle")
                        .labelStyle(.iconOnly)
                        .font(.bitchatSystem(size: 18))
                        .foregroundColor(tint)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("bitchat.composer.recording_cancel")
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(tint.opacity(0.15))
        )
    }

    var composerAccentColor: Color {
        privateConversationModel.selectedPeerID != nil ? Color.orange : palette.accent
    }

    var attachmentButton: some View {
        #if os(iOS)
        Image(systemName: "camera.circle.fill")
            .font(.bitchatSystem(size: 24))
            .foregroundColor(composerAccentColor)
            .modifier(ComposerActionFrame())
            .contentShape(Circle())
            .onTapGesture {
                mediaPickerMode = .photoLibrary
            }
            .onLongPressGesture(minimumDuration: 0.3) {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    mediaPickerMode = .camera
                } else {
                    mediaPickerMode = .photoLibrary
                }
            }
            .accessibilityLabel(Strings.attachPhoto)
            .accessibilityHint(Strings.attachPhotoHint)
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("bitchat.composer.attach")
            // The long-press → camera path is unreachable for VoiceOver users;
            // mirror it as a named action.
            .accessibilityAction(named: Text(String(localized: "content.accessibility.take_photo", comment: "Accessibility action name for taking a photo with the camera"))) {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    mediaPickerMode = .camera
                } else {
                    mediaPickerMode = .photoLibrary
                }
            }
        #else
        Button(action: { mediaPickerMode = .photoLibrary }) {
            Image(systemName: "photo.circle.fill")
                .font(.bitchatSystem(size: 24))
                .foregroundColor(composerAccentColor)
                .modifier(ComposerActionFrame())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Strings.choosePhoto)
        .accessibilityIdentifier("bitchat.composer.attach")
        #endif
    }

    @ViewBuilder
    var sendOrMicButton: some View {
        let hasText = draftModel.messageText.hasNonWhitespaceContent
        if conversationUIModel.canSendVoiceInCurrentContext {
            ZStack {
                micButtonView
                    .opacity(hasText ? 0 : 1)
                    .allowsHitTesting(!hasText)
                    .accessibilityHidden(hasText)
                sendButtonView(enabled: hasText)
                    .opacity(hasText ? 1 : 0)
                    .allowsHitTesting(hasText)
                    .accessibilityHidden(!hasText)
            }
            .modifier(ComposerActionFrame())
        } else {
            sendButtonView(enabled: hasText)
                .modifier(ComposerActionFrame())
        }
    }

    /// Floor courtesy: someone else is talking live in the public channel.
    /// Only advisory — a decentralized mesh has no floor arbiter, so holding
    /// the mic still works; the tint just discourages talk-over.
    var busyTalker: String? {
        guard privateConversationModel.selectedPeerID == nil else { return nil }
        return conversationUIModel.activeLiveVoiceTalker
    }

    /// Recording > floor-busy > default accent. Whether the hold streams
    /// live or records a classic note is signaled by the recording HUD's
    /// LIVE treatment, not the idle button color.
    var micColor: Color {
        if voiceRecordingVM.state.isActive { return .red }
        if busyTalker != nil { return Color.red.opacity(0.6) }
        return composerAccentColor
    }

    var currentVoiceNoteTarget: VoiceNoteTarget {
        if let peerID = privateConversationModel.selectedPeerID {
            return .privateChat(peerID)
        }
        return .publicMesh
    }

    var micButtonView: some View {
        ZStack(alignment: .topTrailing) {
            Image(systemName: "mic.circle.fill")
                .font(.bitchatSystem(size: 24))
                .foregroundColor(isSlideCanceling ? .orange : micColor)
                .scaleEffect(voiceRecordingVM.state.isActive ? 1.15 : 1.0)
                .offset(x: micDragOffsetX)
                .animation(.easeOut(duration: 0.12), value: voiceRecordingVM.state.isActive)
                .modifier(PulsingOpacityModifier(active: busyTalker != nil && !voiceRecordingVM.state.isActive))
                .modifier(ComposerActionFrame())

            if isLiveVoiceReadyNow && !voiceRecordingVM.state.isActive {
                Circle()
                    .fill(Color.red)
                    .frame(width: 8, height: 8)
                    .overlay(Circle().stroke(palette.background, lineWidth: 1.5))
                    .offset(x: -3, y: 3)
            }
        }
        .contentShape(Circle())
        .overlay(
            Color.clear
                .contentShape(Circle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($isMicPressed) { _, pressed, _ in
                            pressed = true
                        }
                        .onChanged { value in
                            if !pressStartedHold {
                                pressStartedHold = true
                                pressFinishedNormally = false
                                voiceRecordingVM.start(
                                    shouldShow: conversationUIModel.canSendVoiceInCurrentContext,
                                    target: currentVoiceNoteTarget,
                                    owner: micOwnerID
                                )
                            }
                            if voiceRecordingVM.state.isActive && voiceRecordingVM.isOwned(by: micOwnerID) {
                                micDragOffsetX = VoiceSlideCancelGesture.visualDragOffsetX(
                                    translationWidth: value.translation.width,
                                    damping: 0.35,
                                    maxMagnitude: 24,
                                    layoutDirection: layoutDirection
                                )
                                let shouldCancel = VoiceSlideCancelGesture.shouldCancel(
                                    translationWidth: value.translation.width,
                                    threshold: VoiceSlideCancelGesture.composerCancelThreshold,
                                    layoutDirection: layoutDirection
                                )
                                if shouldCancel != isSlideCanceling {
                                    isSlideCanceling = shouldCancel
                                    WalkieFeedback.detent()
                                }
                            }
                        }
                        .onEnded { _ in
                            let cancelNow = isSlideCanceling
                            pressFinishedNormally = true
                            pressStartedHold = false
                            isSlideCanceling = false
                            micDragOffsetX = 0
                            if cancelNow {
                                voiceRecordingVM.cancel(owner: micOwnerID)
                            } else {
                                voiceRecordingVM.finish(
                                    owner: micOwnerID,
                                    completion: conversationUIModel.sendVoiceNote(at:target:)
                                )
                            }
                        }
                )
        )
        .onChange(of: isMicPressed) { _, pressed in
            guard !pressed else { return }
            // System touch cancellation (fold/unfold, alert, incoming call, or
            // iOS mic permission prompt) resets `@GestureState` without firing
            // `DragGesture.onEnded`. Cancel the hold cleanly so recording never
            // outlives the press.
            if !pressFinishedNormally && pressStartedHold {
                pressStartedHold = false
                isSlideCanceling = false
                micDragOffsetX = 0
                voiceRecordingVM.cancel(owner: micOwnerID)
            }
            pressFinishedNormally = false
        }
        .onDisappear {
            pressStartedHold = false
            pressFinishedNormally = false
            isSlideCanceling = false
            micDragOffsetX = 0
            voiceRecordingVM.controlRemoved(owner: micOwnerID)
        }
        .accessibilityLabel(Strings.recordVoice)
        .accessibilityValue(
            voiceRecordingVM.state.isActive
            ? Strings.recording
            : busyTalker.map {
                String(format: Strings.someoneSpeakingFormat, locale: .current, $0)
            } ?? ""
        )
        .accessibilityHint(Strings.recordVoiceHint)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("bitchat.composer.voice_hold")
        // Press-and-hold drag gestures can't be activated by VoiceOver;
        // give it a start/stop toggle as the default action.
        .accessibilityAction {
            if voiceRecordingVM.state.isActive {
                voiceRecordingVM.finish(
                    owner: micOwnerID,
                    completion: conversationUIModel.sendVoiceNote(at:target:)
                )
            } else {
                voiceRecordingVM.start(
                    shouldShow: conversationUIModel.canSendVoiceInCurrentContext,
                    target: currentVoiceNoteTarget,
                    owner: micOwnerID
                )
            }
        }
    }

    func sendButtonView(enabled: Bool) -> some View {
        let activeColor = composerAccentColor
        return Button(action: onSendMessage) {
            Image(systemName: "arrow.up.circle.fill")
                .font(.bitchatSystem(size: 24))
                .foregroundColor(enabled ? activeColor : Color.gray)
                .modifier(ComposerActionFrame())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(Strings.sendMessage)
        .accessibilityHint(enabled ? Strings.sendHintReady : Strings.sendHintEmpty)
        .accessibilityIdentifier("bitchat.composer.send")
    }
}

/// Arrow/Tab/Return/Escape navigation shared by the `@mention` and `/command`
/// suggestion panels.
///
/// On macOS the single-line field editor consumes `moveUp:`/`moveDown:` itself,
/// so arrow keys never reach SwiftUI while the composer has focus — the same
/// reason command suggestions (#1504) use an `NSEvent` local monitor. Mentions
/// and commands share this modifier on macOS and use `.onKeyPress` on iOS.
struct AutocompleteKeyboardNavigationModifier: ViewModifier {
    /// Live focus check so focus transitions update interception even across sheet boundaries.
    let isFocused: () -> Bool
    /// Live activity check, not a captured Bool. The macOS monitor closure is
    /// registered once for the view's lifetime; a plain `Bool` would freeze
    /// the value captured at install time (this is a value type), so a panel
    /// that opens after the monitor installs would never intercept a key.
    /// The provider closes over the reference-typed model and reads current
    /// state on every event.
    let isActive: () -> Bool
    let onMove: (Int) -> Void
    let onAccept: (AutocompleteAcceptKey) -> Bool
    let onDismiss: () -> Void

    #if os(macOS)
    @State private var coordinator = AutocompleteKeyMonitorCoordinator()
    #endif

    func body(content: Content) -> some View {
        #if os(macOS)
        content
            .background(
                AutocompleteWindowAnchor(
                    coordinator: coordinator,
                    isFocused: isFocused,
                    isActive: isActive,
                    onMove: onMove,
                    onAccept: onAccept,
                    onDismiss: onDismiss
                )
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            )
            .onAppear {
                coordinator.updateCallbacks(
                    isFocused: isFocused,
                    isActive: isActive,
                    onMove: onMove,
                    onAccept: onAccept,
                    onDismiss: onDismiss
                )
                coordinator.installMonitor()
            }
            .onDisappear {
                coordinator.removeMonitor()
            }
        #else
        content
            .onKeyPress(.upArrow) {
                guard isFocused(), isActive() else { return .ignored }
                onMove(-1)
                return .handled
            }
            .onKeyPress(.downArrow) {
                guard isFocused(), isActive() else { return .ignored }
                onMove(1)
                return .handled
            }
            .onKeyPress(.tab) {
                guard isFocused(), isActive() else { return .ignored }
                return onAccept(.tab) ? .handled : .ignored
            }
            .onKeyPress(.escape) {
                guard isFocused(), isActive() else { return .ignored }
                onDismiss()
                return .handled
            }
        #endif
    }
}

#if os(macOS)
private struct AutocompleteWindowAnchor: NSViewRepresentable {
    let coordinator: AutocompleteKeyMonitorCoordinator
    let isFocused: () -> Bool
    let isActive: () -> Bool
    let onMove: (Int) -> Void
    let onAccept: (AutocompleteAcceptKey) -> Bool
    let onDismiss: () -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        coordinator.anchorView = view
        coordinator.updateCallbacks(
            isFocused: isFocused,
            isActive: isActive,
            onMove: onMove,
            onAccept: onAccept,
            onDismiss: onDismiss
        )
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        coordinator.anchorView = nsView
        coordinator.updateCallbacks(
            isFocused: isFocused,
            isActive: isActive,
            onMove: onMove,
            onAccept: onAccept,
            onDismiss: onDismiss
        )
    }
}

@MainActor
final class AutocompleteKeyMonitorCoordinator {
    weak var anchorView: NSView?
    nonisolated(unsafe) private var keyMonitor: Any?
    private var isFocused: () -> Bool = { false }
    private var isActive: () -> Bool = { false }
    private var onMove: (Int) -> Void = { _ in }
    private var onAccept: (AutocompleteAcceptKey) -> Bool = { _ in false }
    private var onDismiss: () -> Void = {}

    deinit {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
    }

    func updateCallbacks(
        isFocused: @escaping () -> Bool = { true },
        isActive: @escaping () -> Bool,
        onMove: @escaping (Int) -> Void,
        onAccept: @escaping (AutocompleteAcceptKey) -> Bool,
        onDismiss: @escaping () -> Void
    ) {
        self.isFocused = isFocused
        self.isActive = isActive
        self.onMove = onMove
        self.onAccept = onAccept
        self.onDismiss = onDismiss
    }

    /// Builds the `NSEvent` local monitor closure without collapsing a consumed `nil` result.
    func makeMonitorHandler() -> (NSEvent) -> NSEvent? {
        { [weak self] event in
            guard let self else { return event }
            return self.handleKeyDown(event)
        }
    }

    func installMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(
            matching: .keyDown,
            handler: makeMonitorHandler()
        )
    }

    func removeMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
    }

    /// Checks that `eventWindow` matches `hostWindow` with an active field editor and no sheet.
    /// Together with `isFocused`, this keeps sheets, search bars, and other windows untouched.
    static func isWindowEligibleForInterception(
        hostWindow: NSWindow?,
        eventWindow: NSWindow?
    ) -> Bool {
        guard let hostWindow,
              eventWindow === hostWindow,
              hostWindow.attachedSheet == nil,
              let editor = hostWindow.firstResponder as? NSTextView,
              !editor.hasMarkedText() else {
            return false
        }
        return true
    }

    /// Standard autocomplete navigation (aligned with #1504): arrows move
    /// the highlight, return/tab insert, escape dismisses. Returning nil
    /// consumes the event so return completes instead of sending while the
    /// list is up. Inactive monitors pass everything through.
    func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard isFocused(),
              Self.isWindowEligibleForInterception(
                  hostWindow: anchorView?.window,
                  eventWindow: event.window
              ),
              isActive(),
              event.modifierFlags.isDisjoint(with: [.command, .option, .control]) else {
            return event
        }

        switch event.keyCode {
        case 126: // up arrow
            onMove(-1)
            return nil
        case 125: // down arrow
            onMove(1)
            return nil
        case 36, 76: // return, keypad enter
            return onAccept(.returnKey) ? nil : event
        case 48: // tab
            return onAccept(.tab) ? nil : event
        case 53: // escape
            onDismiss()
            return nil
        default:
            return event
        }
    }
}
#endif

struct ComposerActionFrame: ViewModifier {
    // Match the .title2 scaling used by the composer's size-24 icons.
    @ScaledMetric(relativeTo: .title2) private var scaledSize: CGFloat = 36
    func body(content: Content) -> some View {
        content.frame(width: max(36, scaledSize), height: max(36, scaledSize))
    }
}
