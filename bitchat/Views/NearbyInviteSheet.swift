//
// NearbyInviteSheet.swift
// bitchat
//
// Compact App Clip QR / link sheet in the Nearby tab so anyone physically
// nearby can scan a tiny Version 2 QR code (`https://bitchat.free/nearby`)
// and join the live Bluetooth mesh in seconds via the BitChat App Clip.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import SwiftUI

struct NearbyInviteSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppChromeModel.self) private var appChromeModel
    @ThemedPalette private var palette

    @State private var includePeerHint = true
    @State private var copied = false
    @State private var sharePayload: ChannelSharePayload?

    private var activeInvite: NearbyMeshInvite {
        includePeerHint ? appChromeModel.buildNearbyMeshInvite() : NearbyMeshInvite(inviterPeerID: nil)
    }

    private var sheetTitle: String {
        String(localized: "nearby_invite.title", defaultValue: "Invite Nearby", comment: "Title of the sheet for inviting nearby people over Bluetooth")
    }

    private var sheetSubtitle: String {
        String(localized: "nearby_invite.subtitle", defaultValue: "Scan to chat nearby over Bluetooth.", comment: "Subtitle of the Nearby invite QR sheet")
    }

    private var toggleTitle: String {
        String(localized: "nearby_invite.include_tag", defaultValue: "Include my tag", comment: "Toggle to include the sender's peer hint in the Nearby invite QR")
    }

    private var toggleDetail: String {
        String(localized: "nearby_invite.include_tag_subtitle", defaultValue: "Highlights you for a quick DM.", comment: "Helper description for the Include my tag toggle")
    }

    var body: some View {
        VStack(spacing: 0) {
            ThemedSheetHeader(
                title: sheetTitle,
                subtitle: sheetSubtitle,
                onClose: { dismiss() }
            )

            ScrollView {
                VStack(spacing: 16) {
                    ThemedCard(padding: 18, spacing: 14) {
                        VStack(spacing: 12) {
                            QRCodeImage(data: activeInvite.universalURL.absoluteString, size: 220)
                                .padding(14)
                                .background(Color.white)
                                .clipShape(RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous))

                            Text(verbatim: activeInvite.universalURL.absoluteString)
                                .bitchatFont(size: 12, weight: .medium)
                                .foregroundColor(palette.secondary)
                                .multilineTextAlignment(.center)
                                .textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity)
                    }

                    ThemedCard(padding: 12, spacing: 8) {
                        Toggle(isOn: $includePeerHint) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(toggleTitle)
                                    .bitchatFont(size: 13, weight: .semibold)
                                    .foregroundColor(palette.primary)
                                Text(toggleDetail)
                                    .bitchatFont(size: 11)
                                    .foregroundColor(palette.secondary)
                            }
                        }
                        .tint(palette.accent)
                    }

                    VStack(spacing: 10) {
                        Button {
                            sharePayload = ChannelSharePayload(text: activeInvite.sharePayloadText)
                        } label: {
                            Label(
                                String(localized: "friend_invite.action.share", defaultValue: "Share Invite Link", comment: "Primary button to share personal invite link"),
                                systemImage: "square.and.arrow.up"
                            )
                            .bitchatFont(size: 15, weight: .semibold)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(palette.accent)
                            .foregroundColor(palette.accentForeground)
                            .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        Button {
                            ClipboardHelper.copy(activeInvite.universalURL.absoluteString)
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                copied = false
                            }
                        } label: {
                            Label(
                                copied
                                    ? String(localized: "friend_invite.action.copied", defaultValue: "Copied!", comment: "Confirmation after copying invite link")
                                    : String(localized: "friend_invite.action.copy", defaultValue: "Copy Invite Link", comment: "Secondary button to copy invite link"),
                                systemImage: copied ? "checkmark" : "doc.on.doc"
                            )
                            .bitchatFont(size: 14, weight: .medium)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(palette.cardBackground)
                            .overlay(
                                RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous)
                                    .stroke(palette.cardBorder, lineWidth: 1)
                            )
                            .foregroundColor(palette.primary)
                            .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
            }
        }
        .themedSheetBackground()
        .foregroundColor(palette.primary)
        .sheet(item: $sharePayload) { payload in
            ShareActivityView(text: payload.text)
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 520)
        #endif
    }
}
