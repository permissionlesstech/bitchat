//
// ContactDetailSheet.swift
// bitchat
//
// Unified contact profile & verification sheet presented from a 1:1 DM header,
// the People roster, or by tapping a sender's name in chat: combines
// identity/alias, live reachability, quick chat actions, mute/disappearing/
// walkie-talkie controls, shared media, shared private groups, cryptographic
// fingerprint & QR verification, and clear/block safety controls.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct ContactDetailActions {
    var onDirectMessage: (() -> Void)? = nil
    var onMention: ((String) -> Void)? = nil
    var onHug: ((String) -> Void)? = nil
    var onSlap: ((String) -> Void)? = nil
    var onOpenConversation: ((PeerID) -> Void)? = nil
    var blockTarget: ConversationTarget? = nil
}

struct ContactDetailSheet: View {
    @Environment(VerificationModel.self) var verificationModel
    @Environment(PrivateConversationModel.self) var privateConversationModel
    @Environment(PrivateInboxModel.self) var privateInboxModel
    @Environment(ConversationUIModel.self) var conversationUIModel
    @Environment(PeerListModel.self) var peerListModel
    @Environment(\.appViewServices) var viewServices
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.dismiss) var dismiss
    @ThemedPalette var palette

    let peerID: PeerID
    let conversationPeerID: PeerID?
    var fallbackDisplayName: String? = nil
    var isInDirectChat: Bool = false
    var actions: ContactDetailActions = ContactDetailActions()

    @State var aliasDraft = ""
    @State var didLoadAlias = false
    @State var showFingerprints = false
    @State var showQRVerifySheet = false
    @State var showClearConfirm = false
    @State var showBlockConfirm = false
    @State var copiedNpub = false

    var resolvedBlockTarget: ConversationTarget? {
        if let explicitTarget = actions.blockTarget {
            return explicitTarget
        }
        if isInDirectChat {
            return .privateChat(peerID: conversationPeerID ?? peerID, channel: .mesh)
        }
        return nil
    }

    private func sharedImageURLs(for convPeerID: PeerID?) -> [URL] {
        guard let convPeerID else { return [] }
        let messages = privateInboxModel.messages(for: convPeerID)
        return messages.compactMap { msg in
            guard let media = conversationUIModel.mediaAttachment(for: msg),
                  case .image(let url) = media else {
                return nil
            }
            return url
        }.reversed()
    }

    var body: some View {
        let summary = privateConversationModel.contactProfileSummary(
            for: peerID,
            conversationPeerID: conversationPeerID,
            fallbackDisplayName: fallbackDisplayName
        )
        let resolvedConvPeerID = summary.conversationPeerID
        let fpState = verificationModel.fingerprintPresentation(for: peerID)
        let sharedGroups = summary.isGeoPeer || summary.isBridgedPeer
            ? []
            : privateConversationModel.sharedGroups(for: peerID)
        let isBlocked = summary.canBlock && privateConversationModel.isBlocked(peerID: peerID)
        let displayName = summary.displayName
        let avatarTint = summary.isBridgedPeer
            ? Color.cyan
            : peerListModel.colorForPeer(id: peerID, isDark: colorScheme == .dark)
        let nostrProfile = summary.nostrPubkeyHex.flatMap { viewServices.nostrProfileStore.profile(for: $0) }
        let showsQuickActions = hasQuickActions(summary: summary)
        let showsControlsCard = !summary.isBridgedPeer
            && resolvedConvPeerID != nil
            && (isInDirectChat || summary.hasDirectConversation)
        let showsSafetyCard = summary.hasDirectConversation || summary.canBlock

        VStack(spacing: 0) {
            ThemedSheetHeader(
                title: String(localized: "contact.detail.title", defaultValue: "Contact Info", comment: "Title of the unified contact detail sheet"),
                onClose: {
                    commitAlias()
                    dismiss()
                }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    profileCard(
                        displayName: displayName,
                        avatarTint: avatarTint,
                        summary: summary,
                        fpState: fpState,
                        nostrProfile: nostrProfile
                    )

                    if showsQuickActions {
                        quickActionsBar(summary: summary)
                    }

                    if showsControlsCard, let convPeerID = resolvedConvPeerID {
                        controlsCard(
                            convPeerID: convPeerID,
                            isMuted: privateConversationModel.isMuted(for: convPeerID),
                            activeTimer: privateConversationModel.disappearingTimer(for: convPeerID)
                        )
                    }

                    let sharedURLs = sharedImageURLs(for: resolvedConvPeerID)
                    if !sharedURLs.isEmpty {
                        sharedMediaCard(urls: sharedURLs)
                    }

                    if !sharedGroups.isEmpty {
                        sharedGroupsCard(groups: sharedGroups)
                    }

                    if summary.isGeoPeer {
                        if let npub = summary.npub {
                            nostrIdentityCard(
                                npub: npub,
                                pubkeyHex: summary.nostrPubkeyHex,
                                displayName: displayName,
                                sourceGeohash: summary.geoChannelGeohash
                            )
                        }
                    } else if !summary.isBridgedPeer {
                        securityCard(fpState: fpState)
                    }

                    if showsSafetyCard {
                        safetyCard(
                            convPeerID: resolvedConvPeerID,
                            displayName: displayName,
                            hasDirectConversation: summary.hasDirectConversation,
                            canBlock: summary.canBlock,
                            isBlocked: isBlocked
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .themedSheetBackground()
        .foregroundColor(palette.primary)
        .onAppear {
            if !didLoadAlias && fpState.canEditLocalAlias {
                aliasDraft = fpState.localPetname ?? ""
                didLoadAlias = true
            }
        }
        .onChange(of: fpState.theirFingerprint) {
            if !didLoadAlias {
                let updated = verificationModel.fingerprintPresentation(for: peerID)
                if updated.canEditLocalAlias {
                    aliasDraft = updated.localPetname ?? ""
                    didLoadAlias = true
                }
            }
        }
        .onDisappear {
            commitAlias()
        }
        .sheet(isPresented: $showQRVerifySheet) {
            VerificationSheetView(isPresented: $showQRVerifySheet)
                .environment(verificationModel)
        }
        .imagePreviewHost()
        .alert(
            String(localized: "content.clear.confirm_title", defaultValue: "Clear This Chat?", comment: "Confirmation title before clearing DM history"),
            isPresented: $showClearConfirm
        ) {
            Button(
                String(localized: "content.clear.confirm_action", defaultValue: "Clear Chat", comment: "Destructive action to clear chat messages"),
                role: .destructive
            ) {
                if let convPeerID = resolvedConvPeerID {
                    privateConversationModel.clearHistory(for: convPeerID)
                }
            }
            Button(String(localized: "common.cancel"), role: .cancel) {}
        }
        .alert(
            String(
                format: String(localized: "contact.detail.block_confirm_title", defaultValue: "Block %@?", comment: "Confirmation dialog title before blocking a contact"),
                locale: .current,
                displayName
            ),
            isPresented: $showBlockConfirm
        ) {
            Button(
                String(localized: "content.actions.block", defaultValue: "Block", comment: "Destructive action to block a peer"),
                role: .destructive
            ) {
                privateConversationModel.toggleBlock(
                    for: peerID,
                    displayName: displayName,
                    target: resolvedBlockTarget
                )
                dismiss()
            }
            Button(String(localized: "common.cancel"), role: .cancel) {}
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 540)
        #endif
    }

    // MARK: - Sections

    private func hasQuickActions(summary: ContactProfileSummary) -> Bool {
        (actions.onDirectMessage != nil && summary.canDirectMessage)
            || actions.onMention != nil
            || actions.onHug != nil
            || actions.onSlap != nil
    }

    private func quickActionsBar(
        summary: ContactProfileSummary
    ) -> some View {
        let mentionTarget = summary.mentionName
        return HStack(spacing: 8) {
            if let onDirectMessage = actions.onDirectMessage, summary.canDirectMessage {
                quickActionTile(
                    title: String(localized: "content.actions.direct_message", defaultValue: "Direct Message", comment: "Quick action to open a direct message"),
                    systemImage: "bubble.left.fill",
                    tint: palette.accent,
                    isPrimary: true
                ) {
                    commitAlias()
                    onDirectMessage()
                    dismiss()
                }
            }

            if let onMention = actions.onMention {
                quickActionTile(
                    title: String(localized: "content.actions.mention", defaultValue: "Mention", comment: "Quick action to mention a peer"),
                    systemImage: "at",
                    tint: palette.primary
                ) {
                    commitAlias()
                    onMention(mentionTarget)
                    dismiss()
                }
            }

            if let onHug = actions.onHug {
                quickActionTile(
                    title: String(localized: "content.actions.hug", defaultValue: "Hug", comment: "Quick action to hug a peer"),
                    systemImage: "heart.fill",
                    tint: .pink
                ) {
                    commitAlias()
                    onHug(mentionTarget)
                    dismiss()
                }
            }

            if let onSlap = actions.onSlap {
                quickActionTile(
                    title: String(localized: "content.actions.slap", defaultValue: "Slap", comment: "Quick action to slap a peer"),
                    systemImage: "fish.fill",
                    tint: .orange
                ) {
                    commitAlias()
                    onSlap(mentionTarget)
                    dismiss()
                }
            }
        }
    }

    private func quickActionTile(
        title: String,
        systemImage: String,
        tint: Color,
        isPrimary: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.bitchatSystem(size: 16, weight: .semibold))
                    .foregroundColor(isPrimary ? palette.accentForeground : tint)
                Text(verbatim: title)
                    .bitchatFont(size: 11, weight: .semibold)
                    .foregroundColor(isPrimary ? palette.accentForeground : palette.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .padding(.horizontal, 6)
            .background(isPrimary ? palette.accent : palette.cardBackground)
            .overlay(
                RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                    .stroke(isPrimary ? Color.clear : palette.cardBorder, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func profileCard(
        displayName: String,
        avatarTint: Color,
        summary: ContactProfileSummary,
        fpState: FingerprintPresentationState,
        nostrProfile: NostrProtocol.ProfileMetadata?
    ) -> some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(avatarTint.opacity(0.18))
                            .frame(width: 54, height: 54)
                        Text(verbatim: String(displayName.prefix(1)).uppercased())
                            .bitchatFont(size: 22, weight: .bold)
                            .foregroundColor(avatarTint)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(verbatim: displayName)
                                .bitchatFont(size: 18, weight: .bold)
                                .foregroundColor(palette.primary)
                                .lineLimit(1)

                            if !summary.isGeoPeer && !summary.isBridgedPeer {
                                if fpState.isVerified {
                                    Image(systemName: "checkmark.seal.fill")
                                        .font(.bitchatSystem(size: 14))
                                        .foregroundColor(.green)
                                } else if fpState.isVouched {
                                    Image(systemName: "checkmark.seal")
                                        .font(.bitchatSystem(size: 14))
                                        .foregroundColor(.teal)
                                }
                            }
                        }

                        if let nip05 = nostrProfile?.nip05, !nip05.isEmpty {
                            Text(verbatim: nip05)
                                .bitchatFont(size: 12, weight: .medium)
                                .foregroundColor(palette.locationAccent)
                                .lineLimit(1)
                        }

                        HStack(spacing: 6) {
                            let status = reachabilityBadge(for: summary.availability)
                            Image(systemName: status.icon)
                                .font(.bitchatSystem(size: 11, weight: .semibold))
                                .foregroundColor(status.color)
                            Text(status.label)
                                .bitchatFont(size: 12, weight: .medium)
                                .foregroundColor(palette.secondary)
                        }
                    }

                    Spacer(minLength: 0)
                }

                if let about = nostrProfile?.about, !about.isEmpty {
                    Text(verbatim: about)
                        .bitchatFont(size: 13)
                        .foregroundColor(palette.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if fpState.canEditLocalAlias && !summary.isGeoPeer && !summary.isBridgedPeer {
                    let isRAMOnlyContact = !privateConversationModel.allowsEncryptedMediaDiskCache(
                        for: summary.conversationPeerID ?? conversationPeerID ?? peerID
                    )
                    VStack(alignment: .leading, spacing: 6) {
                        Text(String(localized: "fingerprint.local_alias.label", defaultValue: "Local Alias", comment: "Label for local alias field"))
                            .bitchatFont(size: 11, weight: .semibold)
                            .foregroundColor(palette.secondary)

                        TextField(
                            String(localized: "fingerprint.local_alias.placeholder", defaultValue: "Name for this person", comment: "Placeholder for local alias field"),
                            text: $aliasDraft
                        )
                        .textFieldStyle(.plain)
                        .bitchatFont(size: 14)
                        .foregroundColor(palette.primary)
                        .privacyAutocorrectionDisabled(isRAMOnlyContact)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(palette.background)
                        .overlay(
                            RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous)
                                .stroke(palette.cardBorder, lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
                        .onSubmit { commitAlias() }

                        Text(String(localized: "fingerprint.local_alias.hint", defaultValue: "Only on this device. Leave blank to use their claimed nickname.", comment: "Explanation under local alias field"))
                            .bitchatFont(size: 11)
                            .foregroundColor(palette.secondary)
                    }
                }
            }
        }
    }

    private func controlsCard(
        convPeerID: PeerID,
        isMuted: Bool,
        activeTimer: DisappearingTimer
    ) -> some View {
        ThemedCard {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Image(systemName: isMuted ? "bell.slash.fill" : "bell.fill")
                        .font(.bitchatSystem(size: 15, weight: .medium))
                        .foregroundColor(isMuted ? .orange : palette.secondary)
                        .frame(width: 22)

                    Text(String(localized: "contact.detail.mute_notifications", defaultValue: "Mute Notifications", comment: "Toggle label to mute notifications from a contact"))
                        .bitchatFont(size: 14, weight: .medium)
                        .foregroundColor(palette.primary)

                    Spacer()

                    Toggle(
                        String(localized: "contact.detail.mute_notifications", defaultValue: "Mute Notifications", comment: "Toggle label to mute notifications from a contact"),
                        isOn: Binding(
                            get: { isMuted },
                            set: { _ in privateConversationModel.toggleMute(for: convPeerID) }
                        )
                    )
                    .labelsHidden()
                }
                .padding(.vertical, 4)

                Divider().background(palette.divider).padding(.vertical, 8)

                HStack(spacing: 12) {
                    Image(systemName: activeTimer.iconName)
                        .font(.bitchatSystem(size: 15, weight: .medium))
                        .foregroundColor(activeTimer == .off ? palette.secondary : .orange)
                        .frame(width: 22)

                    Text(String(localized: "chat.timer.label", defaultValue: "Disappearing Messages", comment: "Row label for disappearing messages setting"))
                        .bitchatFont(size: 14, weight: .medium)
                        .foregroundColor(palette.primary)

                    Spacer()

                    Menu {
                        ForEach(DisappearingTimer.allCases) { option in
                            Button {
                                privateConversationModel.setDisappearingTimer(option, for: convPeerID)
                            } label: {
                                HStack {
                                    Text(option.displayName)
                                    if activeTimer == option {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(activeTimer.shortLabel)
                                .bitchatFont(size: 13, weight: .semibold)
                                .foregroundColor(activeTimer == .off ? palette.secondary : .orange)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.bitchatSystem(size: 10, weight: .semibold))
                                .foregroundColor(palette.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(palette.background)
                        .clipShape(Capsule())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .accessibilityLabel(String(localized: "chat.timer.label", defaultValue: "Disappearing Messages", comment: "Row label for disappearing messages setting"))
                    .accessibilityValue(activeTimer.displayName)
                }
                .padding(.vertical, 4)

                if !convPeerID.isGeoDM {
                    Divider().background(palette.divider).padding(.vertical, 8)

                    let autoListen = privateConversationModel.autoListenPolicy(for: convPeerID)
                    HStack(spacing: 12) {
                        Image(systemName: autoListen == .never ? "speaker.slash.fill" : "radio")
                            .font(.bitchatSystem(size: 15, weight: .medium))
                            .foregroundColor(autoListen == .always ? palette.accent : palette.secondary)
                            .frame(width: 22)

                        Text(String(localized: "contact.detail.walkie_autolisten", defaultValue: "Walkie-Talkie Auto-Play", comment: "Row label for per-chat live voice auto-play setting"))
                            .bitchatFont(size: 14, weight: .medium)
                            .foregroundColor(palette.primary)

                        Spacer()

                        Menu {
                            ForEach(PTTAutoListenPolicy.allCases) { option in
                                Button {
                                    privateConversationModel.setAutoListenPolicy(option, for: convPeerID)
                                } label: {
                                    HStack {
                                        Text(option.displayName)
                                        if autoListen == option {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(autoListen.shortLabel)
                                    .bitchatFont(size: 13, weight: .semibold)
                                    .foregroundColor(autoListen == .automatic ? palette.secondary : palette.accent)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.bitchatSystem(size: 10, weight: .semibold))
                                    .foregroundColor(palette.secondary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(palette.background)
                            .clipShape(Capsule())
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .accessibilityLabel(String(localized: "contact.detail.walkie_autolisten", defaultValue: "Walkie-Talkie Auto-Play", comment: "Row label for per-chat live voice auto-play setting"))
                        .accessibilityValue(autoListen.displayName)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

}
