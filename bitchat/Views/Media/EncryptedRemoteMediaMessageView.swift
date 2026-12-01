//
// EncryptedRemoteMediaMessageView.swift
// bitchat
//
// Downloads, SHA-256 verifies, and locally AES-256-GCM decrypts private
// Blossom media attachments inside 1:1 DMs and hybrid encrypted groups, then
// renders them with the existing photo reveal and voice-note waveform views.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import SwiftUI

struct EncryptedRemoteMediaMessageView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var theme
    @Environment(\.openImagePreview) private var openImagePreview
    @ThemedPalette private var palette
    @Environment(ConversationUIModel.self) private var conversationUIModel

    let message: BitchatMessage
    let descriptor: EncryptedRemoteMediaDescriptor
    let privatePeer: PeerID?
    let groupPosition: MessageGroupPosition

    private let deliveryStatus: DeliveryStatus
    @State private var localURL: URL?
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var showDeliveryDetail = false

    init(
        message: BitchatMessage,
        descriptor: EncryptedRemoteMediaDescriptor,
        privatePeer: PeerID?,
        groupPosition: MessageGroupPosition = .standalone
    ) {
        self.message = message
        self.descriptor = descriptor
        self.privatePeer = privatePeer
        self.groupPosition = groupPosition
        self.deliveryStatus = message.deliveryStatus
        self._localURL = State(initialValue: BlossomMediaService.cachedDecryptedFileURL(for: descriptor))
    }

    var body: some View {
        let isFromMe = conversationUIModel.isSentByCurrentUser(message)
        let showsDeliveryStatus = conversationUIModel.showsDeliveryStatus(for: message, status: deliveryStatus)
        let isOneToOneDM = (privatePeer != nil) && (privatePeer?.isGroup == false)
        let metadataVisibility = MessageGroupingPolicy.metadataVisibility(
            isSelf: isFromMe,
            isOneToOneDM: isOneToOneDM,
            isBridged: message.isBridged,
            groupPosition: groupPosition,
            deliveryStatus: deliveryStatus,
            showsDeliveryStatus: showsDeliveryStatus
        )

        Group {
            if theme.usesGlassChrome {
                HStack(alignment: .bottom, spacing: 0) {
                    if isFromMe {
                        Spacer(minLength: 44)
                    }

                    VStack(alignment: isFromMe ? .trailing : .leading, spacing: 4) {
                        if metadataVisibility.showsHeader {
                            MessageSenderHeaderView(message: message, privatePeer: privatePeer)
                        }

                        attachmentBody(isFromMe: isFromMe)

                        if metadataVisibility.showsFooterRow {
                            MessageMetadataFooterView(
                                message: message,
                                visibility: metadataVisibility,
                                deliveryStatus: deliveryStatus,
                                showDeliveryDetail: $showDeliveryDetail
                            )
                        }
                    }

                    if !isFromMe {
                        Spacer(minLength: 44)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .center, spacing: 4) {
                        if conversationUIModel.showsVerifiedSeal(for: message, in: privatePeer) {
                            MessageLeadingBadges(showsVerifiedSeal: true)
                        }
                        Text(conversationUIModel.formatMessageHeader(message, colorScheme: colorScheme, theme: theme))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if showsDeliveryStatus {
                            MessageDeliveryStatusButton(status: deliveryStatus, showDetail: $showDeliveryDetail)
                        }
                    }
                    if showsDeliveryStatus {
                        MessageDeliveryDetailCaption(status: deliveryStatus, showDetail: showDeliveryDetail)
                    }
                    attachmentBody(isFromMe: isFromMe)
                }
            }
        }
        .padding(.vertical, theme.usesGlassChrome ? 0 : 4)
        .task(id: descriptor.h) {
            guard EncryptedRemoteMedia.allowsAutomaticFetch(message: message, privatePeer: privatePeer) else {
                return
            }
            await loadIfNeeded()
        }
        .onChange(of: deliveryStatus) {
            if showDeliveryDetail {
                showDeliveryDetail = false
            }
        }
    }

    @ViewBuilder
    private func attachmentBody(isFromMe: Bool) -> some View {
        if let localURL {
            if descriptor.isAudio {
                VoiceNoteView(
                    url: localURL,
                    isSending: false,
                    sendProgress: nil,
                    isLive: false,
                    onCancel: nil
                )
            } else if descriptor.isImage {
                BlockRevealImageView(
                    url: localURL,
                    revealProgress: nil,
                    isSending: false,
                    onCancel: nil,
                    initiallyBlurred: !isFromMe,
                    onOpen: { openImagePreview(localURL) },
                    onDelete: nil
                )
                .frame(maxWidth: 280)
            } else {
                genericPlaceholder(
                    icon: "doc.fill",
                    label: descriptor.n
                )
            }
        } else if let loadError {
            Button {
                Task { await loadIfNeeded(force: true) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(palette.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            descriptor.isAudio
                                ? String(localized: "media.encrypted.retry_voice", defaultValue: "Tap to load encrypted voice note", comment: "Retry label for encrypted remote voice note")
                                : (descriptor.isImage
                                    ? String(localized: "media.encrypted.retry_photo", defaultValue: "Tap to load encrypted photo", comment: "Retry label for encrypted remote photo")
                                    : String(localized: "media.encrypted.retry_file", defaultValue: "Tap to load encrypted file", comment: "Retry label for encrypted remote file"))
                        )
                        .bitchatFont(size: 13, weight: .medium)
                        .foregroundColor(palette.primary)
                        Text(verbatim: loadError)
                            .bitchatFont(size: 11)
                            .foregroundColor(palette.secondary)
                            .lineLimit(2)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(palette.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(palette.cardBorder, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        } else {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(
                    descriptor.isAudio
                        ? String(localized: "media.encrypted.loading_voice", defaultValue: "Decrypting voice note…", comment: "Loading indicator for encrypted remote voice note")
                        : (descriptor.isImage
                            ? String(localized: "media.encrypted.loading_photo", defaultValue: "Decrypting photo…", comment: "Loading indicator for encrypted remote photo")
                            : String(localized: "media.encrypted.loading_file", defaultValue: "Decrypting file…", comment: "Loading indicator for encrypted remote file"))
                )
                .bitchatFont(size: 13)
                .foregroundColor(palette.secondary)
            }
            .accessibilityElement(children: .combine)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(palette.cardBackground)
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(palette.cardBorder, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func genericPlaceholder(icon: String, label: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundColor(palette.accent)
            Text(verbatim: label)
                .bitchatFont(size: 13, weight: .medium)
                .foregroundColor(palette.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(palette.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @MainActor
    private func loadIfNeeded(force: Bool = false) async {
        if !force, localURL != nil { return }
        if isLoading { return }
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            let url = try await BlossomMediaService.shared.downloadAndDecryptBlob(descriptor)
            localURL = url
        } catch {
            loadError = error.localizedDescription
        }
    }
}
