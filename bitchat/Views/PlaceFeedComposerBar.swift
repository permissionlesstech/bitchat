//
// PlaceFeedComposerBar.swift
// bitchat
//

import SwiftUI

/// Isolated composer child view so typing in the Place Feed text field never
/// invalidates `PlaceFeedView`/`PlaceFeedContent` or re-runs `UnifiedNotices.merge`
/// and `PlaceFeedOrganizer.organize` on every keystroke.
struct PlaceFeedComposerBar: View {
    let composerIdentityLabel: String
    let isPublicHandleActive: Bool
    let isTeleported: Bool
    let isSending: Bool
    let maxDraftLines: Int
    @Bindable var draft: ComposerTextDraft
    @Binding var expiry: PostExpiry
    @Binding var pendingAttachments: [NostrProtocol.MediaAttachment]
    let isUploadingMedia: Bool
    @Binding var mediaUploadError: String?
    let onToggleIdentity: () -> Void
    let onAttachPhoto: () -> Void
    let onSubmit: (String) -> Bool

    @Environment(\.colorScheme) private var colorScheme
    @ThemedPalette private var palette

    private var sendEnabled: Bool {
        let trimmed = draft.text.trimmed
        return !trimmed.isEmpty && trimmed.utf8.count <= BoardWireConstants.contentMaxBytes && !isSending
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button(action: onToggleIdentity) {
                    HStack(spacing: 4) {
                        Image(systemName: isPublicHandleActive ? "person.crop.circle.fill" : "theatermasks.fill")
                            .font(.bitchatSystem(size: 10, weight: .semibold))
                            .foregroundColor(isPublicHandleActive ? palette.accent : PeerColorContrast.selfColor(isDark: colorScheme == .dark))
                        Text(
                            String(
                                format: String(localized: "place_feed.composer.posting_as", defaultValue: "Posting as %@", comment: "Label showing the unlinkable per-place identity used to sign a feed post"),
                                locale: .current,
                                composerIdentityLabel
                            )
                        )
                        .bitchatFont(size: 11, weight: .medium)
                        .foregroundColor(palette.secondary)
                        .lineLimit(1)
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.bitchatSystem(size: 9, weight: .semibold))
                            .foregroundColor(palette.secondary.opacity(0.75))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(palette.cardBackground)
                    .overlay(Capsule().stroke(palette.cardBorder, lineWidth: 1))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                if isTeleported {
                    Text(String(localized: "place_feed.badge.teleported", defaultValue: "teleported", comment: "Badge indicating a post was published remotely while teleported"))
                        .bitchatFont(size: 10, weight: .medium)
                        .foregroundColor(palette.accentBlue)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(palette.accentBlue.opacity(0.14))
                        .clipShape(Capsule())
                }

                Spacer(minLength: 4)

                PostExpiryMenu(selection: $expiry, allowsPermanent: true)
            }
            .padding(.horizontal, 12)

            if isUploadingMedia || !pendingAttachments.isEmpty || mediaUploadError != nil {
                HStack(spacing: 6) {
                    if isUploadingMedia {
                        ProgressView()
                            .scaleEffect(0.75)
                        Text(
                            NetworkActivationService.persistedTorPreference()
                                ? String(localized: "place_feed.media.uploading", defaultValue: "Uploading over Tor…", comment: "Status while uploading an EXIF-stripped image to Blossom over Tor")
                                : String(localized: "media.image.accessibility.sending")
                        )
                            .bitchatFont(size: 11)
                            .foregroundColor(palette.secondary)
                    } else if !pendingAttachments.isEmpty {
                        Image(systemName: "photo.badge.checkmark")
                            .font(.bitchatSystem(size: 11, weight: .semibold))
                            .foregroundColor(palette.locationAccent)
                        Text(
                            pendingAttachments.count == 1
                                ? String(localized: "place_feed.media.attached", defaultValue: "1 photo attached", comment: "Indicator that an uploaded Blossom image is attached to the draft")
                                : "\(pendingAttachments.count) · \(String(localized: "media.image.accessibility.revealed"))"
                        )
                            .bitchatFont(size: 11, weight: .medium)
                            .foregroundColor(palette.locationAccent)
                        Spacer()
                        Button {
                            pendingAttachments.removeAll()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.bitchatSystem(size: 13))
                                .foregroundColor(palette.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "common.clear", defaultValue: "Clear", comment: "Remove attached photos"))
                        .accessibilityHint(Text(verbatim: "Removes attached photos from this post"))
                    } else if let mediaUploadError {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.bitchatSystem(size: 11))
                            .foregroundColor(palette.alertRed)
                        Text(mediaUploadError)
                            .bitchatFont(size: 11)
                            .foregroundColor(palette.alertRed)
                            .lineLimit(1)
                        Spacer()
                        Button {
                            self.mediaUploadError = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.bitchatSystem(size: 13))
                                .foregroundColor(palette.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "common.close", defaultValue: "Close", comment: "Dismiss media upload error"))
                        .accessibilityHint(Text(verbatim: "Dismisses the media upload error"))
                    }
                }
                .padding(.horizontal, 12)
            }

            HStack(alignment: .bottom, spacing: 8) {
                Button(action: onAttachPhoto) {
                    Image(systemName: "photo")
                        .font(.bitchatSystem(size: 17, weight: .medium))
                        .foregroundColor(pendingAttachments.isEmpty ? palette.secondary : palette.locationAccent)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .disabled(isUploadingMedia || pendingAttachments.count >= NostrProtocol.maxAttachmentsPerNote)
                .accessibilityLabel(String(localized: "place_feed.media.attach", defaultValue: "Attach image", comment: "Button to attach an EXIF-stripped image via Blossom"))

                TextField(
                    String(localized: "place_feed.composer.placeholder", defaultValue: "Post to this place…", comment: "Placeholder text for the Place Feed post composer"),
                    text: $draft.text,
                    axis: .vertical
                )
                .textFieldStyle(.plain)
                .bitchatFont(size: 15)
                .foregroundColor(palette.primary)
                .privacyAutocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.sentences)
                #endif
                .lineLimit(1...maxDraftLines)
                .padding(.vertical, 8)
                .padding(.horizontal, 10)
                .themedInputBackground()
                .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    guard let content = draft.text.trimmedOrNilIfEmpty else { return }
                    if onSubmit(content) {
                        draft.text = ""
                    }
                } label: {
                    if isSending {
                        ProgressView()
                            .frame(width: 32, height: 32)
                    } else {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.bitchatSystem(size: 26, weight: .medium))
                            .foregroundColor(sendEnabled ? palette.accent : palette.secondary.opacity(0.4))
                            .frame(width: 32, height: 32)
                    }
                }
                .buttonStyle(.plain)
                .disabled(!sendEnabled)
                .accessibilityLabel(String(localized: "place_feed.action.post", defaultValue: "Post", comment: "Accessibility label for the Place Feed submit button"))
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 6)
        }
        .padding(.top, 8)
        .themedChromePanel(edge: .bottom)
    }
}

struct FeedComposerHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
