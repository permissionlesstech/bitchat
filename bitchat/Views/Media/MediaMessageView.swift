//
//  MediaMessageView.swift
//  bitchat
//
//  Created by Islam on 30/03/2026.
//

import SwiftUI
import BitFoundation

struct MediaMessageView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var theme
    @Environment(\.openImagePreview) private var openImagePreview
    @Environment(ConversationUIModel.self) private var conversationUIModel
    let message: BitchatMessage
    let media: BitchatMessage.Media
    let privatePeer: PeerID?
    let groupPosition: MessageGroupPosition
    /// Value snapshot of the message's mutable delivery status, captured at
    /// construction (see `TextMessageView.deliveryStatus`): `BitchatMessage`
    /// is a reference type mutated in place, and SwiftUI compares reference
    /// fields by identity, so without the snapshot a status-only change
    /// (send progress, delivered → read) would not re-render this row.
    private let deliveryStatus: DeliveryStatus
    @State private var showDeliveryDetail = false

    init(
        message: BitchatMessage,
        media: BitchatMessage.Media,
        privatePeer: PeerID? = nil,
        groupPosition: MessageGroupPosition = .standalone
    ) {
        self.message = message
        self.media = media
        self.privatePeer = privatePeer
        self.groupPosition = groupPosition
        self.deliveryStatus = message.deliveryStatus
    }

    var body: some View {
        let isFromMe = conversationUIModel.isMediaMessageFromCurrentUser(message)
        let state = mediaSendState(for: deliveryStatus, isFromMe: isFromMe)
        let cancelAction: (() -> Void)? = state.canCancel ? { conversationUIModel.cancelMediaSend(messageID: message.id) } : nil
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
                            MessageSenderHeaderView(message: message)
                        }

                        mediaContent(isFromMe: isFromMe, state: state, cancelAction: cancelAction)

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
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .center, spacing: 4) {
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

                    mediaContent(isFromMe: isFromMe, state: state, cancelAction: cancelAction)
                }
            }
        }
        .padding(.vertical, theme.usesGlassChrome ? 0 : 4)
        // Collapse the revealed caption when the status advances (e.g.
        // sending → sent → delivered) so a detail opened for one state
        // doesn't linger and silently morph into another. Guarded write:
        // under a message storm many rows change status within one frame,
        // and an unconditional state write per change trips SwiftUI's
        // "tried to update multiple times per frame" re-entrancy warning.
        .onChange(of: deliveryStatus) {
            if showDeliveryDetail {
                showDeliveryDetail = false
            }
        }
    }

    @ViewBuilder
    private func mediaContent(
        isFromMe: Bool,
        state: (isSending: Bool, progress: Double?, canCancel: Bool),
        cancelAction: (() -> Void)?
    ) -> some View {
        switch media {
        case .voice(let url):
            VoiceNoteView(
                url: url,
                isSending: state.isSending,
                sendProgress: state.progress,
                isLive: conversationUIModel.isLiveVoiceMessage(message),
                onCancel: cancelAction
            )
        case .image(let url):
            BlockRevealImageView(
                url: url,
                revealProgress: state.progress,
                isSending: state.isSending,
                onCancel: cancelAction,
                initiallyBlurred: !isFromMe,
                onOpen: {
                    if !state.isSending {
                        openImagePreview(url)
                    }
                },
                onDelete: !isFromMe ? { conversationUIModel.deleteMediaMessage(messageID: message.id) } : nil
            )
            .frame(maxWidth: 280)
        case .file(let url):
            FileAttachmentView(
                url: url,
                isSending: state.isSending,
                sendProgress: state.progress,
                onCancel: cancelAction,
                onDelete: !isFromMe ? { conversationUIModel.deleteMediaMessage(messageID: message.id) } : nil
            )
        }
    }

    private func mediaSendState(for deliveryStatus: DeliveryStatus, isFromMe: Bool) -> (isSending: Bool, progress: Double?, canCancel: Bool) {
        // A received message is never in a send state: BitchatMessage defaults
        // private messages to .sending, so an incoming message's status must
        // not drive the reveal mask or disable the reveal tap.
        guard isFromMe else { return (false, nil, false) }
        var isSending = false
        var progress: Double?
        switch deliveryStatus {
        case .sending:
            isSending = true
            progress = 0
        case .partiallyDelivered(let reached, let total):
            if total > 0 {
                isSending = true
                progress = Double(reached) / Double(total)
            }
        case .notSentYet, .sent, .carried, .read, .delivered, .failed:
            break
        }
        let canCancel = isSending && conversationUIModel.isSentByCurrentUser(message)
        let clamped = progress.map { max(0, min(1, $0)) }
        return (isSending, isSending ? clamped : nil, canCancel)
    }
}
