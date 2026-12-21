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

    static func allowsEmoteQuickActions(
        for peerID: PeerID,
        isCurrentOneToOneDM: Bool,
        actionsTargetThisList: Bool
    ) -> Bool {
        !isCurrentOneToOneDM && !peerID.isBridge && actionsTargetThisList
    }
}

struct ContactDetailSheet: View {
    @Environment(VerificationModel.self) private var verificationModel
    @Environment(PrivateConversationModel.self) private var privateConversationModel
    @Environment(PrivateInboxModel.self) private var privateInboxModel
    @Environment(ConversationUIModel.self) private var conversationUIModel
    @Environment(PeerListModel.self) private var peerListModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @ThemedPalette private var palette

    let peerID: PeerID
    let conversationPeerID: PeerID?
    var fallbackDisplayName: String? = nil
    var isInDirectChat: Bool = false
    var actions: ContactDetailActions = ContactDetailActions()

    @State private var aliasDraft = ""
    @State private var didLoadAlias = false
    @State private var showFingerprintsOverride: Bool? = nil
    @State private var showQRVerifySheet = false
    @State private var showClearConfirm = false
    @State private var showBlockConfirm = false
    @State private var copiedNpub = false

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
        let nostrProfile = summary.nostrPubkeyHex.flatMap { NostrProfileStore.shared.profile(for: $0) }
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
                    target: actions.blockTarget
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

    private func sharedMediaCard(urls: [URL]) -> some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(String(localized: "contact.detail.shared_media", defaultValue: "Shared Media", comment: "Section header for shared media in contact detail sheet"))
                        .bitchatFont(size: 13, weight: .semibold)
                        .foregroundColor(palette.primary)
                    Spacer()
                    Text(verbatim: "\(urls.count)")
                        .bitchatFont(size: 12, weight: .medium)
                        .foregroundColor(palette.secondary)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(urls.prefix(12), id: \.self) { url in
                            ContactMediaThumbnail(url: url)
                        }
                    }
                }
            }
        }
    }

    private func sharedGroupsCard(groups: [BitchatGroup]) -> some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(localized: "contact.detail.shared_groups", defaultValue: "Groups in Common", comment: "Section header for shared private groups in contact detail sheet"))
                    .bitchatFont(size: 13, weight: .semibold)
                    .foregroundColor(palette.primary)

                ForEach(Array(groups.enumerated()), id: \.element.groupID) { index, group in
                    if index > 0 {
                        Divider().background(palette.divider)
                    }
                    Button {
                        if let onOpenConversation = actions.onOpenConversation {
                            onOpenConversation(group.peerID)
                        } else {
                            privateConversationModel.openConversation(for: group.peerID)
                        }
                        dismiss()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "person.3.fill")
                                .font(.bitchatSystem(size: 13, weight: .semibold))
                                .foregroundColor(palette.accent)
                                .frame(width: 28, height: 28)
                                .background(palette.accent.opacity(0.14))
                                .clipShape(Circle())

                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: group.name)
                                    .bitchatFont(size: 14, weight: .semibold)
                                    .foregroundColor(palette.primary)
                                Text(
                                    String(
                                        format: String(localized: "group.info.members_count", defaultValue: "%lld members", comment: "Member count subtitle for a shared group"),
                                        locale: .current,
                                        group.members.count
                                    )
                                )
                                .bitchatFont(size: 11)
                                .foregroundColor(palette.secondary)
                            }

                            Spacer()

                            Image(systemName: "chevron.right")
                                .font(.bitchatSystem(size: ChromeMetrics.rowChevronSize, weight: .semibold))
                                .flipsForRightToLeftLayoutDirection(true)
                                .foregroundColor(palette.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func nostrIdentityCard(
        npub: String,
        pubkeyHex: String?,
        displayName: String,
        sourceGeohash: String?
    ) -> some View {
        let followsStore = NostrFollowsStore.shared
        let profileStore = NostrProfileStore.shared
        let normalizedHex = pubkeyHex.flatMap { NostrProtocol.normalizePubkeyHex($0) }
        let isFollowing = normalizedHex.map { followsStore.isFollowing($0) } ?? false
        let isExplicitlyFollowing = normalizedHex.map { followsStore.isExplicitlyFollowing($0) } ?? false
        let isContactOnlyFollow = isFollowing && !isExplicitlyFollowing

        return ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield.fill")
                        .font(.bitchatSystem(size: 16, weight: .semibold))
                        .foregroundColor(.purple)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "fingerprint.title", defaultValue: "Security Verification", comment: "Title for security section"))
                            .bitchatFont(size: 14, weight: .semibold)
                            .foregroundColor(palette.primary)
                        Text(String(localized: "content.private.transport.nostr_geo", defaultValue: "Encrypted · Nostr location DM", comment: "Nostr DM encryption summary"))
                            .bitchatFont(size: 12)
                            .foregroundColor(palette.secondary)
                    }

                    Spacer()
                }

                HStack(spacing: 8) {
                    Text(verbatim: abbreviatedNpub(npub))
                        .bitchatFont(size: 12, weight: .medium)
                        .foregroundColor(palette.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        ClipboardHelper.copy(npub)
                        copiedNpub = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                            copiedNpub = false
                        }
                    } label: {
                        Label(
                            copiedNpub
                                ? String(localized: "public_profile.action.copied", defaultValue: "Copied", comment: "Confirmation after copying npub")
                                : String(localized: "public_profile.action.copy_npub", defaultValue: "Copy npub", comment: "Button copying npub"),
                            systemImage: copiedNpub ? "checkmark" : "doc.on.doc"
                        )
                        .bitchatFont(size: 12, weight: .semibold)
                        .foregroundColor(palette.accent)
                    }
                    .buttonStyle(.plain)
                }
                .padding(10)
                .background(palette.background)
                .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))

                if let normalizedHex {
                    Button {
                        if isExplicitlyFollowing {
                            followsStore.unfollow(normalizedHex)
                        } else if followsStore.follow(
                            normalizedHex,
                            alias: displayName,
                            sourceGeohash: sourceGeohash
                        ) {
                            profileStore.ensureProfiles(for: [normalizedHex])
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isFollowing ? "checkmark" : "person.badge.plus")
                                .font(.bitchatSystem(size: 13, weight: .semibold))
                            Text(
                                isFollowing
                                    ? String(localized: "public_profile.status.following", defaultValue: "Following", comment: "Button indicating contact is followed in Home Feed")
                                    : String(localized: "public_profile.action.follow", defaultValue: "Follow", comment: "Button to follow this Nostr author in Home Feed")
                            )
                            .bitchatFont(size: 13, weight: .semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(isFollowing ? palette.accent.opacity(0.14) : palette.accent)
                        .foregroundColor(isFollowing ? palette.accent : palette.accentForeground)
                        .overlay(
                            RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous)
                                .stroke(isFollowing ? palette.accent.opacity(0.35) : Color.clear, lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(isContactOnlyFollow)
                }
            }
        }
    }

    static func shouldExpandFingerprints(
        override: Bool?,
        canToggleVerification: Bool,
        isVerified: Bool
    ) -> Bool {
        override ?? (canToggleVerification && !isVerified)
    }

    private func securityCard(fpState: FingerprintPresentationState) -> some View {
        let isFingerprintsExpanded = Self.shouldExpandFingerprints(
            override: showFingerprintsOverride,
            canToggleVerification: fpState.canToggleVerification,
            isVerified: fpState.isVerified
        )
        return ThemedCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: fpState.isVerified ? "checkmark.shield.fill" : "lock.shield.fill")
                        .font(.bitchatSystem(size: 16, weight: .semibold))
                        .foregroundColor(fpState.isVerified ? .green : palette.accent)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "fingerprint.title", defaultValue: "Security Verification", comment: "Title for security verification section"))
                            .bitchatFont(size: 14, weight: .semibold)
                            .foregroundColor(palette.primary)
                        Text(fpState.encryptionStatus.description)
                            .bitchatFont(size: 12)
                            .foregroundColor(palette.secondary)
                    }

                    Spacer()

                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showFingerprintsOverride = !isFingerprintsExpanded
                        }
                    } label: {
                        Image(systemName: isFingerprintsExpanded ? "chevron.up" : "chevron.down")
                            .font(.bitchatSystem(size: 12, weight: .semibold))
                            .foregroundColor(palette.secondary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle().inset(by: -8))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "fingerprint.title", defaultValue: "Security Verification", comment: "Title for security verification section"))
                    .accessibilityValue(
                        isFingerprintsExpanded
                            ? String(localized: "common.expanded", defaultValue: "Expanded", comment: "Accessibility state for an expanded disclosure section")
                            : String(localized: "common.collapsed", defaultValue: "Collapsed", comment: "Accessibility state for a collapsed disclosure section")
                    )
                }

                if fpState.isVouched && !fpState.isVerified {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.seal")
                                .font(.bitchatSystem(size: 12))
                                .foregroundColor(.teal)
                            Text(
                                String(
                                    format: String(localized: "fingerprint.message.vouched_by", comment: "Vouched-by count"),
                                    locale: .current,
                                    fpState.voucherCount
                                )
                            )
                            .bitchatFont(size: 12)
                            .foregroundColor(.teal)
                        }

                        if !fpState.voucherNames.isEmpty {
                            Text(verbatim: fpState.voucherNames.joined(separator: ", "))
                                .bitchatFont(size: 11)
                                .foregroundColor(palette.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                if isFingerprintsExpanded {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(String(localized: "fingerprint.their_label"))
                            .bitchatFont(size: 11, weight: .bold)
                            .foregroundColor(palette.secondary)

                        if let fp = fpState.theirFingerprint {
                            fingerprintBlock(fp)
                        } else {
                            Text(String(localized: "fingerprint.handshake_pending"))
                                .bitchatFont(size: 12)
                                .foregroundColor(.orange)
                        }

                        Text(String(localized: "fingerprint.your_label"))
                            .bitchatFont(size: 11, weight: .bold)
                            .foregroundColor(palette.secondary)
                            .padding(.top, 4)

                        fingerprintBlock(fpState.myFingerprint)

                        if fpState.canToggleVerification && !fpState.isVerified {
                            Text(
                                String(
                                    format: String(localized: "fingerprint.message.verify_hint", comment: "Instruction to compare fingerprints with a named peer"),
                                    locale: .current,
                                    fpState.peerNickname
                                )
                            )
                            .bitchatFont(size: 11)
                            .foregroundColor(palette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                        }
                    }
                }

                HStack(spacing: 8) {
                    if fpState.canToggleVerification {
                        Button {
                            if fpState.isVerified {
                                verificationModel.unverifyFingerprint(for: peerID)
                            } else {
                                verificationModel.verifyFingerprint(for: peerID)
                            }
                        } label: {
                            Text(fpState.isVerified
                                ? String(localized: "fingerprint.action.remove_verification", defaultValue: "Remove verification", comment: "Contact sheet button that removes a peer's verified status")
                                : String(localized: "fingerprint.action.mark_verified", defaultValue: "Mark as verified", comment: "Contact sheet button that marks a peer as verified"))
                                .bitchatFont(size: 13, weight: .semibold)
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9)
                                .background(fpState.isVerified ? Color(red: 0.75, green: 0.12, blue: 0.12) : Color(red: 0.08, green: 0.50, blue: 0.22))
                                .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        showQRVerifySheet = true
                    } label: {
                        Label(
                            String(localized: "contact.detail.verify_qr", defaultValue: "Verify QR", comment: "Button to open QR code verification sheet"),
                            systemImage: "qrcode"
                        )
                        .bitchatFont(size: 13, weight: .semibold)
                        .foregroundColor(palette.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(palette.background)
                        .overlay(
                            RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous)
                                .stroke(palette.cardBorder, lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func fingerprintBlock(_ fingerprint: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(verbatim: formattedFingerprint(fingerprint))
                .bitchatFont(size: 12)
                .foregroundColor(palette.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                ClipboardHelper.copy(fingerprint)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.bitchatSystem(size: 12))
                    .foregroundColor(palette.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "common.copy", defaultValue: "Copy", comment: "Copy fingerprint"))
        }
        .padding(10)
        .background(palette.background)
        .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
    }

    private func safetyCard(
        convPeerID: PeerID?,
        displayName: String,
        hasDirectConversation: Bool,
        canBlock: Bool,
        isBlocked: Bool
    ) -> some View {
        ThemedCard {
            VStack(spacing: 0) {
                if hasDirectConversation, convPeerID != nil {
                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "trash")
                                .font(.bitchatSystem(size: 14, weight: .medium))
                                .frame(width: 22)
                            Text(String(localized: "content.clear.confirm_action", defaultValue: "Clear Chat", comment: "Action to clear messages in this conversation"))
                                .bitchatFont(size: 14, weight: .medium)
                            Spacer()
                        }
                        .foregroundColor(.red)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if canBlock {
                        Divider().background(palette.divider).padding(.vertical, 6)
                    }
                }

                if canBlock {
                    Button(role: isBlocked ? nil : .destructive) {
                        if isBlocked {
                            privateConversationModel.toggleBlock(
                                for: peerID,
                                displayName: displayName,
                                target: actions.blockTarget
                            )
                        } else {
                            showBlockConfirm = true
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: isBlocked ? "hand.raised.slash" : "hand.raised.fill")
                                .font(.bitchatSystem(size: 14, weight: .medium))
                                .frame(width: 22)
                            Text(
                                isBlocked
                                    ? String(localized: "contact.detail.unblock", defaultValue: "Unblock Contact", comment: "Action to unblock a blocked contact")
                                    : String(localized: "contact.detail.block", defaultValue: "Block Contact", comment: "Action to block a contact")
                            )
                            .bitchatFont(size: 14, weight: .medium)
                            Spacer()
                        }
                        .foregroundColor(isBlocked ? palette.accent : .red)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Helpers

    private func reachabilityBadge(for availability: ContactAvailability) -> (icon: String, color: Color, label: String) {
        switch availability {
        case .bluetoothConnected:
            return ("dot.radiowaves.left.and.right", palette.accentBlue, String(localized: "inbox.status.nearby_ble", defaultValue: "Nearby over Bluetooth", comment: "Reachability status"))
        case .meshReachable:
            return ("point.3.filled.connected.trianglepath.dotted", palette.accentBlue, String(localized: "inbox.status.mesh_relayed", defaultValue: "Reachable on mesh", comment: "Reachability status"))
        case .nostrAvailable:
            return ("globe", .purple, String(localized: "content.accessibility.available_nostr", defaultValue: "Available via Nostr", comment: "Reachability status"))
        case .nostrQueued:
            return ("clock.arrow.circlepath", .purple.opacity(0.85), String(localized: "content.private.transport.group_nostr_queued", defaultValue: "Encrypted · Queued for Nostr relay", comment: "Queued Nostr status"))
        case .bridged:
            return ("network", Color.cyan, String(localized: "bridge_people.section_title", defaultValue: "across the bridge", comment: "Reachability status for a bridged peer"))
        case .offline:
            return ("antenna.radiowaves.left.and.right.slash", palette.secondary, String(localized: "mesh_peers.state.offline", defaultValue: "Offline", comment: "Reachability status"))
        }
    }

    private func abbreviatedNpub(_ npub: String) -> String {
        guard npub.count > 20 else { return npub }
        return "\(npub.prefix(12))…\(npub.suffix(6))"
    }

    private func formattedFingerprint(_ fingerprint: String) -> String {
        let upper = fingerprint.uppercased()
        var formatted = ""
        for (index, char) in upper.enumerated() {
            if index > 0 && index % 4 == 0 {
                formatted += (index % 16 == 0) ? "\n" : " "
            }
            formatted.append(char)
        }
        return formatted
    }

    private func commitAlias() {
        let state = verificationModel.fingerprintPresentation(for: peerID)
        guard state.canEditLocalAlias, didLoadAlias else { return }
        let current = state.localPetname ?? ""
        let trimmed = aliasDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != current else { return }
        verificationModel.setLocalPetname(trimmed.isEmpty ? nil : trimmed, for: peerID)
    }
}

private struct ContactMediaThumbnail: View {
    @Environment(\.openImagePreview) private var openImagePreview
    let url: URL

    #if os(iOS)
    @State private var image: UIImage?
    #else
    @State private var image: NSImage?
    #endif

    var body: some View {
        Button {
            openImagePreview(url)
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.secondary.opacity(0.15))
                if let image {
                    Image(platformImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "photo")
                        .font(.bitchatSystem(size: 16))
                        .foregroundColor(.secondary)
                }
            }
            .frame(width: 68, height: 68)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "media.image.accessibility.preview", defaultValue: "Shared photo", comment: "Accessibility label for a shared photo thumbnail"))
        .task(id: url) {
            let thumbSize = ImageDownsampler.contactThumbnailMaxPixelSize
            if let cached = ImageDownsampler.cachedImage(for: url, maxPixelSize: thumbSize) {
                image = cached
                return
            }
            let targetURL = url
            let loaded = await Task.detached(priority: .userInitiated) {
                ImageDownsampler.loadDownsampledImage(from: targetURL, maxPixelSize: thumbSize)
            }.value
            if !Task.isCancelled, let loaded {
                image = loaded
            }
        }
    }
}
