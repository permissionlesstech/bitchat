//
// PlaceThreadSheet.swift
// bitchat
//
// Thread sheet for a Place Feed kind-1 root post, displaying chronological
// NIP-10 replies, NIP-25 emoji reactions, and a NIP-13 PoW-mined reply composer.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

struct PlaceThreadSheet: View {
    let rootNote: LocationNotesManager.Note
    let geohash: String
    let senderNickname: String
    let isTeleported: Bool
    @ObservedObject var manager: LocationNotesManager

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @ThemedPalette private var palette

    private let followsStore = NostrFollowsStore.shared
    private let profileStore = NostrProfileStore.shared
    @ObservedObject private var moderationStore = ContentModerationStore.shared

    /// Optional nested reply target inside the thread (nil replies directly to rootNote).
    @State private var replyTarget: LocationNotesManager.Note?
    @State private var blockedPubkeys: Set<String> = LocalWebOfTrustService.shared.blockedNostrPubkeys()
    /// Reply whose author waits for the Block confirmation.
    @State private var replyPendingBlock: LocationNotesManager.Note?
    @State private var showReplyBlockConfirm = false
    /// Reply waiting for the Report & Hide dialog.
    @State private var replyPendingReport: LocationNotesManager.Note?
    @State private var pendingReplyReportReason: ContentReportReason?
    /// Author whose profile sheet is currently presented from the root post or a reply.
    @State private var selectedAuthorProfile: FeedAuthorProfileTarget?
    /// Bumped when the user submits a reply so the thread scrolls down to show it.
    @State private var scrollToSubmittedReplyToken: UInt = 0

    private static let threadBottomAnchorID = "place-thread-bottom"

    private var replies: [LocationNotesManager.Note] {
        let all = manager.replies(forRootID: rootNote.id)
        let hiddenIDs = moderationStore.reportedContentIDs
        guard !blockedPubkeys.isEmpty || !hiddenIDs.isEmpty else { return all }
        return all.filter { !blockedPubkeys.contains($0.pubkey.lowercased()) && !hiddenIDs.contains($0.id) }
    }

    private func replyCountHeader(count: Int) -> String {
        if count == 1 {
            return String(localized: "place_feed.thread.replies_one", defaultValue: "1 reply", comment: "Header count when a Place Feed thread has 1 reply")
        }
        return String(
            format: String(localized: "place_feed.thread.replies_many", defaultValue: "%lld replies", comment: "Header count when a Place Feed thread has multiple replies"),
            locale: .current,
            count
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            ThemedSheetHeader(
                title: String(localized: "place_feed.thread.title", defaultValue: "Thread", comment: "Title of the Place Feed thread sheet"),
                subtitle: "#\(geohash)",
                onClose: { dismiss() }
            )

            let currentReplies = replies
            let repliesByID = Dictionary(currentReplies.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if let error = manager.errorMessage {
                            ThemedCard {
                                HStack(spacing: 6) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundColor(palette.alertRed)
                                        .font(.system(size: 12))
                                    Text(error)
                                        .bitchatFont(size: 12)
                                        .foregroundColor(palette.primary)
                                    Spacer()
                                }
                                Button(String(localized: "location_notes.action.dismiss")) {
                                    manager.clearError()
                                }
                                .bitchatFont(size: 12, weight: .semibold)
                                .foregroundColor(palette.accent)
                                .buttonStyle(.plain)
                            }
                        }

                        // Root post card
                        let rootIsOwn = manager.isOwnNote(rootNote)
                        let rootSourceGeohash = rootNote.geohash.trimmedOrNilIfEmpty ?? geohash
                        let rootDisplayName = profileStore.displayName(
                            for: rootNote.pubkey,
                            fallbackNickname: rootNote.nickname
                        )
                        PlaceFeedPostCard(
                            item: NoticeItem(note: rootNote),
                            isOwn: rootIsOwn,
                            replyCount: currentReplies.count,
                            reactions: manager.reactions(forNoteID: rootNote.id),
                            authorDisplayName: rootDisplayName,
                            authorNip05: profileStore.profile(for: rootNote.pubkey)?.nip05,
                            authorTrust: LocalWebOfTrustService.shared.trust(forNostrPubkey: rootNote.pubkey),
                            isFollowingAuthor: followsStore.isFollowing(rootNote.pubkey),
                            onTapAuthor: {
                                selectedAuthorProfile = FeedAuthorProfileTarget(
                                    pubkeyHex: rootNote.pubkey,
                                    fallbackNickname: rootNote.nickname,
                                    sourceGeohash: rootSourceGeohash,
                                    isOwn: rootIsOwn
                                )
                            },
                            onToggleFollow: rootIsOwn ? nil : {
                                followsStore.toggleFollow(
                                    rootNote.pubkey,
                                    alias: rootDisplayName,
                                    sourceGeohash: rootSourceGeohash
                                )
                                if followsStore.isFollowing(rootNote.pubkey) {
                                    profileStore.ensureProfiles(for: [rootNote.pubkey])
                                }
                            },
                            onBlockAuthor: rootIsOwn ? nil : {
                                let hex = rootNote.pubkey
                                LocalWebOfTrustService.shared.blockNostrAuthor(hex)
                                followsStore.unfollow(hex)
                                blockedPubkeys.insert(hex.lowercased())
                                dismiss()
                            },
                            onReportContent: rootIsOwn ? nil : { reason in
                                moderationStore.reportAndHideContent(id: rootNote.id, reason: reason)
                                dismiss()
                            },
                            onOpenThread: { replyTarget = nil },
                            onToggleReaction: { emoji in
                                manager.toggleReaction(emoji: emoji, on: rootNote)
                            },
                            onDelete: {
                                if manager.delete(note: rootNote) {
                                    dismiss()
                                }
                            }
                        )

                        // Section divider / reply count
                        if !currentReplies.isEmpty {
                            ThemedSectionLabel(text: replyCountHeader(count: currentReplies.count).uppercased())
                                .padding(.horizontal, 4)
                                .padding(.top, 2)

                            ForEach(currentReplies) { reply in
                                replyRow(reply, parentReply: reply.replyToEventID.flatMap { repliesByID[$0] })
                            }
                        } else {
                            Text(String(localized: "place_feed.thread.no_replies", defaultValue: "No replies yet — start the conversation.", comment: "Empty state inside a Place Feed thread with zero replies"))
                                .bitchatFont(size: 13)
                                .foregroundColor(palette.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 28)
                        }

                        Color.clear
                            .frame(height: 1)
                            .id(Self.threadBottomAnchorID)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .scrollDismissesKeyboard(.interactively)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onChange(of: scrollToSubmittedReplyToken) { _, _ in
                    DispatchQueue.main.async {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(Self.threadBottomAnchorID, anchor: .bottom)
                        }
                    }
                }
            }

            PlaceThreadComposerBar(
                isSending: manager.isSending,
                replyTarget: $replyTarget,
                onSubmit: submitReply
            )
        }
        .themedSurface()
        .onAppear {
            blockedPubkeys = LocalWebOfTrustService.shared.blockedNostrPubkeys()
        }
        .onReceive(NotificationCenter.default.publisher(for: SecureIdentityStateManager.blockedUsersDidChangeNotification)) { _ in
            blockedPubkeys = LocalWebOfTrustService.shared.blockedNostrPubkeys()
        }
        .alert(
            replyBlockConfirmTitle,
            isPresented: $showReplyBlockConfirm,
            presenting: replyPendingBlock
        ) { reply in
            Button(
                String(localized: "content.actions.block", defaultValue: "Block", comment: "Destructive action to block a peer"),
                role: .destructive
            ) {
                let hex = reply.pubkey
                LocalWebOfTrustService.shared.blockNostrAuthor(hex)
                NostrFollowsStore.shared.unfollow(hex)
                blockedPubkeys.insert(hex.lowercased())
            }
            Button(String(localized: "common.cancel"), role: .cancel) {}
        }
        .confirmationDialog(
            String(localized: "moderation.report.title", defaultValue: "Report & Hide Content", comment: "Confirmation dialog title when reporting and hiding content"),
            isPresented: Binding(
                get: { replyPendingReport != nil && pendingReplyReportReason == nil },
                set: { if !$0 && pendingReplyReportReason == nil { replyPendingReport = nil } }
            ),
            titleVisibility: .visible
        ) {
            ForEach(ContentReportReason.allCases) { reason in
                Button(reason.localizedTitle) {
                    pendingReplyReportReason = reason
                }
            }
            Button(String(localized: "common.cancel"), role: .cancel) {
                replyPendingReport = nil
            }
        } message: {
            Text(String(localized: "moderation.report.message", defaultValue: "This hides the content on your device immediately. You can also block the author so their future posts stay hidden.", comment: "Explanation in report and hide content confirmation"))
        }
        .confirmationDialog(
            String(localized: "moderation.report.title", defaultValue: "Report & Hide Content", comment: "Confirmation dialog title when reporting and hiding content"),
            isPresented: Binding(
                get: { replyPendingReport != nil && pendingReplyReportReason != nil },
                set: {
                    if !$0 {
                        pendingReplyReportReason = nil
                        replyPendingReport = nil
                    }
                }
            ),
            titleVisibility: .visible
        ) {
            Button(
                String(localized: "moderation.report.hide_only", defaultValue: "Report & Hide", comment: "Button to report and hide a single post or message"),
                role: .destructive
            ) {
                if let reply = replyPendingReport, let reason = pendingReplyReportReason {
                    moderationStore.reportAndHideContent(id: reply.id, reason: reason)
                }
                pendingReplyReportReason = nil
                replyPendingReport = nil
            }
            Button(
                String(localized: "moderation.report.hide_and_block", defaultValue: "Hide & Block Author", comment: "Button to hide the reported content and block its author"),
                role: .destructive
            ) {
                if let reply = replyPendingReport, let reason = pendingReplyReportReason {
                    moderationStore.reportAndHideContent(id: reply.id, reason: reason)
                    let hex = reply.pubkey
                    LocalWebOfTrustService.shared.blockNostrAuthor(hex)
                    NostrFollowsStore.shared.unfollow(hex)
                    blockedPubkeys.insert(hex.lowercased())
                }
                pendingReplyReportReason = nil
                replyPendingReport = nil
            }
            Button(String(localized: "common.cancel"), role: .cancel) {
                pendingReplyReportReason = nil
                replyPendingReport = nil
            }
        } message: {
            Text(String(localized: "moderation.report.message", defaultValue: "This hides the content on your device immediately. You can also block the author so their future posts stay hidden.", comment: "Explanation in report and hide content confirmation"))
        }
        .sheet(item: $selectedAuthorProfile) { target in
            FeedAuthorProfileSheet(target: target) {
                blockedPubkeys.insert(target.pubkeyHex.lowercased())
                if target.pubkeyHex.lowercased() == rootNote.pubkey.lowercased() {
                    dismiss()
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 460, minHeight: 560, idealHeight: 660)
        #endif
        .themedSheetBackground()
    }

    private var replyBlockConfirmTitle: String {
        let name = replyPendingBlock.map {
            NostrProfileStore.shared.displayName(for: $0.pubkey, fallbackNickname: $0.nickname)
        } ?? ""
        return String(
            format: String(localized: "contact.detail.block_confirm_title", defaultValue: "Block %@?", comment: "Confirmation dialog title before blocking a contact"),
            locale: .current,
            name
        )
    }

    private func replyRow(
        _ reply: LocationNotesManager.Note,
        parentReply: LocationNotesManager.Note?
    ) -> some View {
        let isOwn = manager.isOwnNote(reply)
        let authorColor = isOwn
            ? PeerColorContrast.selfColor(isDark: colorScheme == .dark)
            : Color(peerSeed: reply.pubkey, isDark: colorScheme == .dark)
        let reactions = manager.reactions(forNoteID: reply.id)
        let resolvedAuthorName = profileStore.displayName(
            for: reply.pubkey,
            fallbackNickname: reply.nickname
        )
        let replySourceGeohash = reply.geohash.trimmedOrNilIfEmpty ?? geohash
        let isFollowingReplyAuthor = followsStore.isFollowing(reply.pubkey)
        let isExplicitlyFollowingReplyAuthor = followsStore.isExplicitlyFollowing(reply.pubkey)
        let authorTrust = LocalWebOfTrustService.shared.trust(forNostrPubkey: reply.pubkey)
        let openReplyAuthorProfile = {
            selectedAuthorProfile = FeedAuthorProfileTarget(
                pubkeyHex: reply.pubkey,
                fallbackNickname: reply.nickname,
                sourceGeohash: replySourceGeohash,
                isOwn: isOwn
            )
        }

        return HStack(alignment: .top, spacing: 10) {
            Rectangle()
                .fill(palette.divider)
                .frame(width: 2)
                .padding(.leading, 8)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Button(action: openReplyAuthorProfile) {
                        HStack(spacing: 5) {
                            Text(verbatim: String(resolvedAuthorName.prefix(1)).uppercased())
                                .bitchatFont(size: 10, weight: .bold)
                                .foregroundColor(authorColor)
                                .frame(width: 22, height: 22)
                                .background(authorColor.opacity(0.15))
                                .clipShape(Circle())

                            Text(verbatim: "@\(resolvedAuthorName)")
                                .bitchatFont(size: 13, weight: .semibold)
                                .foregroundColor(authorColor)
                                .lineLimit(1)

                            Text(verbatim: "#\(reply.authorSuffix)")
                                .bitchatFont(size: 11)
                                .foregroundColor(palette.secondary)
                                .lineLimit(1)

                            if case .verified = authorTrust {
                                Image(systemName: "checkmark.seal.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundColor(.green)
                            } else if case .vouched = authorTrust {
                                Image(systemName: "person.badge.shield.checkmark.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundColor(palette.locationAccent)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Text(verbatim: "·")
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.secondary)
                    Text(PlaceFeedTimestamp.text(for: reply.createdAt))
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.secondary)
                        .lineLimit(1)
                    if reply.isTeleported {
                        Image(systemName: "globe")
                            .font(.system(size: 10))
                            .foregroundColor(palette.accentBlue)
                    }
                    if reply.hasVerifiedPoW {
                        Image(systemName: "bolt.shield.fill")
                            .font(.system(size: 10))
                            .foregroundColor(palette.secondary)
                    }
                    Spacer(minLength: 4)
                    if isOwn {
                        Button {
                            manager.delete(note: reply)
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(palette.secondary)
                                .frame(width: 26, height: 26)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "board.action.delete", defaultValue: "delete", comment: "Delete own reply"))
                    } else {
                        Menu {
                            Button(action: openReplyAuthorProfile) {
                                Label(
                                    String(localized: "contact.detail.title", defaultValue: "Contact Info", comment: "Open reply author's profile"),
                                    systemImage: "person.crop.circle"
                                )
                            }
                            if !isFollowingReplyAuthor || isExplicitlyFollowingReplyAuthor {
                                Button {
                                    followsStore.toggleFollow(
                                        reply.pubkey,
                                        alias: resolvedAuthorName,
                                        sourceGeohash: replySourceGeohash
                                    )
                                    if followsStore.isFollowing(reply.pubkey) {
                                        profileStore.ensureProfiles(for: [reply.pubkey])
                                    }
                                } label: {
                                    Label(
                                        isExplicitlyFollowingReplyAuthor
                                            ? String(localized: "public_profile.action.unfollow", defaultValue: "Unfollow", comment: "Unfollow reply author")
                                            : String(localized: "public_profile.action.follow", defaultValue: "Follow", comment: "Follow reply author"),
                                        systemImage: isExplicitlyFollowingReplyAuthor ? "person.badge.minus" : "person.badge.plus"
                                    )
                                }
                            }
                            Divider()
                            Button {
                                replyPendingReport = reply
                            } label: {
                                Label(
                                    String(localized: "content.actions.report", defaultValue: "Report & Hide", comment: "Action to report and hide objectionable content"),
                                    systemImage: "flag"
                                )
                            }
                            Button(role: .destructive) {
                                replyPendingBlock = reply
                                showReplyBlockConfirm = true
                            } label: {
                                Label(
                                    String(localized: "content.actions.block"),
                                    systemImage: "hand.raised.slash"
                                )
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(palette.secondary)
                                .frame(width: 26, height: 26)
                                .contentShape(Rectangle())
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .accessibilityLabel(String(localized: "content.actions.title"))
                    }
                }

                if let parentReply {
                    Text(
                        String(
                            format: String(localized: "place_feed.composer.replying_to", defaultValue: "Replying to @%@", comment: "Indicator showing which author a nested reply targets"),
                            locale: .current,
                            parentReply.shortAuthorName
                        )
                    )
                    .bitchatFont(size: 11)
                    .foregroundColor(palette.accent)
                }

                Text(reply.content)
                    .bitchatFont(size: 14)
                    .foregroundColor(palette.primary)
                    .fixedSize(horizontal: false, vertical: true)

                if !reply.attachments.isEmpty {
                    VStack(spacing: 8) {
                        ForEach(reply.attachments) { attachment in
                            BlossomMediaAttachmentView(attachment: attachment)
                        }
                    }
                }

                HStack(spacing: 6) {
                    Button {
                        replyTarget = reply
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrowshape.turn.up.left")
                                .font(.system(size: 11, weight: .medium))
                            Text(String(localized: "place_feed.action.reply", defaultValue: "Reply", comment: "Reply to a comment in a thread"))
                                .bitchatFont(size: 11, weight: .medium)
                        }
                        .foregroundColor(palette.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(palette.secondary.opacity(0.08))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    ForEach(reactions) { reaction in
                        Button {
                            manager.toggleReaction(emoji: reaction.emoji, on: reply)
                        } label: {
                            HStack(spacing: 3) {
                                Text(verbatim: reaction.emoji)
                                    .font(.system(size: 11))
                                Text(verbatim: "\(reaction.count)")
                                    .bitchatFont(size: 11, weight: .semibold)
                            }
                            .foregroundColor(reaction.includesCurrentUser ? palette.accent : palette.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                reaction.includesCurrentUser
                                    ? palette.accent.opacity(0.16)
                                    : palette.secondary.opacity(0.08)
                            )
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Menu {
                        ForEach(MessageInteractionCodec.quickReactionPalette, id: \.self) { emoji in
                            Button {
                                manager.toggleReaction(emoji: emoji, on: reply)
                            } label: {
                                Text(verbatim: emoji)
                            }
                        }
                    } label: {
                        Image(systemName: "face.smiling")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(palette.secondary)
                            .frame(width: 24, height: 22)
                            .background(palette.secondary.opacity(0.08))
                            .clipShape(Capsule())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .accessibilityLabel(String(localized: "place_feed.action.react", defaultValue: "React", comment: "React to a thread reply"))

                    Spacer(minLength: 0)
                }
                .padding(.top, 2)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.cardBackground)
            .overlay(
                RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                    .stroke(palette.cardBorder, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous))
        }
    }

    private func submitReply(_ content: String) -> Bool {
        let target = replyTarget ?? rootNote
        let reference = NostrProtocol.ThreadReference(
            rootEventID: rootNote.id,
            replyEventID: target.id == rootNote.id ? nil : target.id,
            replyAuthorPubkey: target.pubkey
        )
        if manager.sendFeedPost(
            content: content,
            nickname: senderNickname,
            expiresAt: nil,
            urgent: false,
            teleported: isTeleported,
            replyTo: reference
        ) {
            replyTarget = nil
            scrollToSubmittedReplyToken &+= 1
            return true
        }
        return false
    }
}

/// Isolated reply composer holding its own draft `@State` so typing never
/// invalidates or re-renders the `PlaceThreadSheet` reply `LazyVStack`.
private struct PlaceThreadComposerBar: View {
    let isSending: Bool
    @Binding var replyTarget: LocationNotesManager.Note?
    let onSubmit: (String) -> Bool

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ThemedPalette private var palette
    @State private var replyDraft = ""

    private var maxDraftLines: Int {
        dynamicTypeSize.isAccessibilitySize ? 5 : 3
    }

    private var sendEnabled: Bool {
        let trimmed = replyDraft.trimmed
        return !trimmed.isEmpty && trimmed.utf8.count <= BoardWireConstants.contentMaxBytes && !isSending
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let target = replyTarget {
                HStack(spacing: 6) {
                    Text(
                        String(
                            format: String(localized: "place_feed.composer.replying_to", defaultValue: "Replying to @%@", comment: "Indicator showing which author a nested reply targets"),
                            locale: .current,
                            target.shortAuthorName
                        )
                    )
                    .bitchatFont(size: 11, weight: .medium)
                    .foregroundColor(palette.accent)
                    Spacer()
                    Button {
                        replyTarget = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(palette.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "common.cancel", defaultValue: "Cancel", comment: "Clear nested reply target"))
                }
                .padding(.horizontal, 12)
            }

            HStack(alignment: .bottom, spacing: 8) {
                TextField(
                    String(localized: "place_feed.composer.reply_placeholder", defaultValue: "Write a reply…", comment: "Placeholder text for the Place Feed thread reply composer"),
                    text: $replyDraft,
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
                    guard let content = replyDraft.trimmedOrNilIfEmpty else { return }
                    if onSubmit(content) {
                        replyDraft = ""
                    }
                } label: {
                    if isSending {
                        ProgressView()
                            .frame(width: 32, height: 32)
                    } else {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 26, weight: .medium))
                            .foregroundColor(sendEnabled ? palette.accent : palette.secondary.opacity(0.4))
                            .frame(width: 32, height: 32)
                    }
                }
                .buttonStyle(.plain)
                .disabled(!sendEnabled)
                .accessibilityLabel(String(localized: "place_feed.action.reply", defaultValue: "Reply", comment: "Submit reply button"))
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 6)
        }
        .padding(.top, 8)
        .themedChromePanel(edge: .bottom)
    }
}
