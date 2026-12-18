import SwiftUI

// MARK: - Feed Post Card

struct PlaceFeedPostCard: View {
    let item: NoticeItem
    let isOwn: Bool
    let replyCount: Int
    let reactions: [AggregatedReaction]
    var authorDisplayName: String? = nil
    var authorNip05: String? = nil
    var authorTrust: FeedAuthorTrust? = nil
    var placeBadgeLabel: String? = nil
    var isFollowingAuthor: Bool = false
    var onTapAuthor: (() -> Void)? = nil
    var onTapPlace: (() -> Void)? = nil
    var onToggleFollow: (() -> Void)? = nil
    var onBlockAuthor: (() -> Void)? = nil
    var onReportContent: ((ContentReportReason) -> Void)? = nil
    var onOpenThread: (() -> Void)? = nil
    var onToggleReaction: ((String) -> Void)? = nil
    let onDelete: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @ThemedPalette private var palette
    @State private var showBlockConfirm = false
    @State private var showReportDialog = false
    @State private var pendingReportReason: ContentReportReason?

    private var resolvedAuthorName: String {
        if let authorDisplayName {
            return authorDisplayName
        }
        if let note = item.nostrNote {
            return NostrProfileStore.shared.displayName(for: note.pubkey, fallbackNickname: note.nickname)
        }
        return item.author
    }

    private var resolvedNip05: String? {
        if let authorNip05 {
            return authorNip05
        }
        guard let note = item.nostrNote else { return nil }
        return NostrProfileStore.shared.profile(for: note.pubkey)?.nip05
    }

    private var authorColor: Color {
        isOwn
            ? PeerColorContrast.selfColor(isDark: colorScheme == .dark)
            : Color(peerSeed: item.authorColorSeed, isDark: colorScheme == .dark)
    }

    private var avatarInitial: String {
        String(resolvedAuthorName.prefix(1)).uppercased()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header row: avatar + author + timestamp + badges + follow/delete
            HStack(alignment: .top, spacing: 10) {
                authorIdentityHeader

                Spacer(minLength: 4)

                if let onToggleFollow, !isOwn {
                    Button(action: onToggleFollow) {
                        Text(
                            isFollowingAuthor
                                ? String(localized: "public_profile.status.following", defaultValue: "Following", comment: "Badge button indicating author is currently followed")
                                : String(localized: "public_profile.action.follow", defaultValue: "Follow", comment: "Button to follow an author")
                        )
                        .bitchatFont(size: 11, weight: .semibold)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(isFollowingAuthor ? palette.accent.opacity(0.14) : palette.secondary.opacity(0.10))
                        .foregroundColor(isFollowingAuthor ? palette.accent : palette.secondary)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }

                if !isOwn && (onBlockAuthor != nil || onReportContent != nil) {
                    Menu {
                        if onReportContent != nil {
                            Button {
                                showReportDialog = true
                            } label: {
                                Label(
                                    String(localized: "content.actions.report", defaultValue: "Report & Hide", comment: "Action to report and hide objectionable content"),
                                    systemImage: "flag"
                                )
                            }
                        }
                        if onBlockAuthor != nil {
                            Button(role: .destructive) {
                                showBlockConfirm = true
                            } label: {
                                Label(
                                    String(localized: "content.actions.block"),
                                    systemImage: "hand.raised.slash"
                                )
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(palette.secondary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .accessibilityLabel(String(localized: "content.actions.title"))
                }

                if isOwn {
                    Button(action: onDelete) {
                        Image(systemName: "trash")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(palette.secondary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "board.action.delete", defaultValue: "delete", comment: "Delete action for own posts"))
                }
            }

            if let placeBadgeLabel {
                Button {
                    onTapPlace?()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "mappin.and.ellipse")
                            .font(.system(size: 10, weight: .semibold))
                        Text(verbatim: placeBadgeLabel)
                            .bitchatFont(size: 11, weight: .medium)
                            .lineLimit(1)
                    }
                    .foregroundColor(palette.locationAccent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(palette.locationAccent.opacity(0.12))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            // Post content
            Text(item.content)
                .bitchatFont(size: 15)
                .foregroundColor(palette.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            // Validated Blossom media attachments (Stealth/Tor tap-to-load)
            if let attachments = item.nostrNote?.attachments, !attachments.isEmpty {
                VStack(spacing: 8) {
                    ForEach(attachments) { attachment in
                        BlossomMediaAttachmentView(attachment: attachment)
                    }
                }
            }

            // Action & reaction bar (Nostr posts support NIP-10 replies and NIP-25 reactions)
            if item.nostrNote != nil, (onOpenThread != nil || onToggleReaction != nil) {
                actionBar
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                .stroke(item.isUrgent ? palette.alertRed.opacity(0.4) : palette.cardBorder, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture {
            if item.nostrNote != nil, let onOpenThread {
                onOpenThread()
            }
        }
        // Block adds this key to the shared Nostr blocklist, which also
        // filters its chats and DMs, so ask first, as Contact Detail does.
        .alert(
            String(
                format: String(localized: "contact.detail.block_confirm_title", defaultValue: "Block %@?", comment: "Confirmation dialog title before blocking a contact"),
                locale: .current,
                resolvedAuthorName
            ),
            isPresented: $showBlockConfirm
        ) {
            Button(
                String(localized: "content.actions.block", defaultValue: "Block", comment: "Destructive action to block a peer"),
                role: .destructive
            ) {
                onBlockAuthor?()
            }
            Button(String(localized: "common.cancel"), role: .cancel) {}
        }
        .confirmationDialog(
            String(localized: "moderation.report.title", defaultValue: "Report & Hide Content", comment: "Confirmation dialog title when reporting and hiding content"),
            isPresented: $showReportDialog,
            titleVisibility: .visible
        ) {
            ForEach(ContentReportReason.allCases) { reason in
                Button(reason.localizedTitle) {
                    pendingReportReason = reason
                }
            }
            Button(String(localized: "common.cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "moderation.report.message", defaultValue: "This hides the content on your device immediately. You can also block the author so their future posts stay hidden.", comment: "Explanation in report and hide content confirmation"))
        }
        .confirmationDialog(
            String(localized: "moderation.report.title", defaultValue: "Report & Hide Content", comment: "Confirmation dialog title when reporting and hiding content"),
            isPresented: Binding(
                get: { pendingReportReason != nil },
                set: { if !$0 { pendingReportReason = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(
                String(localized: "moderation.report.hide_only", defaultValue: "Report & Hide", comment: "Button to report and hide a single post or message"),
                role: .destructive
            ) {
                if let reason = pendingReportReason {
                    onReportContent?(reason)
                }
                pendingReportReason = nil
            }
            if let onBlockAuthor {
                Button(
                    String(localized: "moderation.report.hide_and_block", defaultValue: "Hide & Block Author", comment: "Button to hide the reported content and block its author"),
                    role: .destructive
                ) {
                    if let reason = pendingReportReason {
                        onReportContent?(reason)
                    }
                    onBlockAuthor()
                    pendingReportReason = nil
                }
            }
            Button(String(localized: "common.cancel"), role: .cancel) {
                pendingReportReason = nil
            }
        } message: {
            Text(String(localized: "moderation.report.message", defaultValue: "This hides the content on your device immediately. You can also block the author so their future posts stay hidden.", comment: "Explanation in report and hide content confirmation"))
        }
    }

    @ViewBuilder
    private var authorIdentityHeader: some View {
        let content = HStack(alignment: .top, spacing: 10) {
            Text(verbatim: avatarInitial)
                .bitchatFont(size: 13, weight: .bold)
                .foregroundColor(authorColor)
                .frame(width: 32, height: 32)
                .background(authorColor.opacity(0.15))
                .clipShape(Circle())

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(verbatim: "@\(resolvedAuthorName)")
                        .bitchatFont(size: 14, weight: .semibold)
                        .foregroundColor(authorColor)
                        .lineLimit(1)

                    if let suffix = item.authorSuffix {
                        Text(verbatim: "#\(suffix)")
                            .bitchatFont(size: 11)
                            .foregroundColor(palette.secondary)
                            .lineLimit(1)
                    }

                    Text(verbatim: "·")
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.secondary)

                    Text(PlaceFeedTimestamp.text(for: item.createdAt))
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.secondary)
                        .lineLimit(1)
                }

                if let nip05 = resolvedNip05, !nip05.isEmpty {
                    Text(verbatim: nip05)
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.locationAccent)
                        .lineLimit(1)
                }

                metadataBadges
            }
        }
        if let onTapAuthor {
            Button(action: onTapAuthor) {
                content
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            content
        }
    }

    private var resolvedAuthorTrust: FeedAuthorTrust {
        if let authorTrust {
            return authorTrust
        }
        guard let pubkey = item.nostrNote?.pubkey else { return .none }
        return LocalWebOfTrustService.shared.trust(forNostrPubkey: pubkey)
    }

    @ViewBuilder
    private var metadataBadges: some View {
        let trust = resolvedAuthorTrust
        let hasExpiry = item.expiresAt.map { $0 > Date() } ?? false
        let showBadges = item.isUrgent || trust.isTrusted || item.isTeleported || item.powDifficulty >= NostrProtocol.verifiedPoWThresholdBits || item.isBoardPost || hasExpiry
        if showBadges {
            HStack(spacing: 6) {
                if case .verified = trust {
                    HStack(spacing: 3) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 9, weight: .semibold))
                        Text(String(localized: "place_feed.badge.verified", defaultValue: "verified", comment: "Badge for an author directly verified in person"))
                            .bitchatFont(size: 10, weight: .semibold)
                    }
                    .foregroundColor(.green)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.green.opacity(0.14))
                    .clipShape(Capsule())
                } else if case .vouched = trust {
                    HStack(spacing: 3) {
                        Image(systemName: "person.badge.shield.checkmark.fill")
                            .font(.system(size: 9, weight: .semibold))
                        Text(String(localized: "place_feed.badge.vouched", defaultValue: "vouched", comment: "Badge for an author transitively vouched by verified peers"))
                            .bitchatFont(size: 10, weight: .semibold)
                    }
                    .foregroundColor(palette.locationAccent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.locationAccent.opacity(0.14))
                    .clipShape(Capsule())
                }
                if item.isUrgent {
                    HStack(spacing: 3) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 9, weight: .semibold))
                        Text(String(localized: "board.urgent_badge", defaultValue: "urgent", comment: "Badge shown on urgent board posts"))
                            .bitchatFont(size: 10, weight: .semibold)
                    }
                    .foregroundColor(palette.alertRed)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.alertRed.opacity(0.14))
                    .clipShape(Capsule())
                }

                if item.isBoardPost {
                    HStack(spacing: 3) {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .font(.system(size: 9, weight: .semibold))
                        Text(String(localized: "notices.source.mesh", defaultValue: "mesh", comment: "Source badge for notices carried by the mesh"))
                            .bitchatFont(size: 10, weight: .medium)
                    }
                    .foregroundColor(palette.locationAccent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.locationAccent.opacity(0.12))
                    .clipShape(Capsule())
                }

                if item.isTeleported {
                    HStack(spacing: 3) {
                        Image(systemName: "globe")
                            .font(.system(size: 9, weight: .medium))
                        Text(String(localized: "place_feed.badge.teleported", defaultValue: "teleported", comment: "Badge indicating a post was published remotely while teleported"))
                            .bitchatFont(size: 10, weight: .medium)
                    }
                    .foregroundColor(palette.accentBlue)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.accentBlue.opacity(0.12))
                    .clipShape(Capsule())
                }

                if item.powDifficulty >= NostrProtocol.verifiedPoWThresholdBits {
                    HStack(spacing: 2) {
                        Image(systemName: "bolt.shield.fill")
                            .font(.system(size: 9, weight: .semibold))
                        Text(verbatim: "\(String(localized: "place_feed.badge.pow", defaultValue: "PoW", comment: "Proof of work badge label")) \(item.powDifficulty)")
                            .bitchatFont(size: 10, weight: .medium)
                    }
                    .foregroundColor(palette.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.secondary.opacity(0.10))
                    .clipShape(Capsule())
                }

                if let expiresAt = item.expiresAt, expiresAt > Date() {
                    Text(
                        String(
                            format: String(localized: "notices.fades", defaultValue: "fades %@", comment: "Shown on notices with an expiry"),
                            locale: .current,
                            PlaceFeedTimestamp.relativeFormatter.localizedString(for: expiresAt, relativeTo: Date())
                        )
                    )
                    .bitchatFont(size: 10)
                    .foregroundColor(palette.secondary.opacity(0.85))
                    .lineLimit(1)
                }
            }
        }
    }

    private var actionBar: some View {
        HStack(spacing: 8) {
            if let onOpenThread {
                Button(action: onOpenThread) {
                    HStack(spacing: 4) {
                        Image(systemName: replyCount > 0 ? "bubble.right.fill" : "bubble.right")
                            .font(.system(size: 12, weight: .medium))
                        if replyCount > 0 {
                            Text(verbatim: "\(replyCount)")
                                .bitchatFont(size: 12, weight: .semibold)
                        } else {
                            Text(String(localized: "place_feed.action.reply", defaultValue: "Reply", comment: "Button to open thread and reply to a post"))
                                .bitchatFont(size: 12, weight: .medium)
                        }
                    }
                    .foregroundColor(replyCount > 0 ? palette.accent : palette.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(palette.secondary.opacity(0.08))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            if let onToggleReaction {
                // Existing NIP-25 reaction chips
                ForEach(reactions) { reaction in
                    Button {
                        onToggleReaction(reaction.emoji)
                    } label: {
                        HStack(spacing: 3) {
                            Text(verbatim: reaction.emoji)
                                .font(.system(size: 12))
                            Text(verbatim: "\(reaction.count)")
                                .bitchatFont(size: 11, weight: .semibold)
                        }
                        .foregroundColor(reaction.includesCurrentUser ? palette.accent : palette.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            reaction.includesCurrentUser
                                ? palette.accent.opacity(0.16)
                                : palette.secondary.opacity(0.08)
                        )
                        .overlay(
                            Capsule().stroke(
                                reaction.includesCurrentUser ? palette.accent.opacity(0.4) : Color.clear,
                                lineWidth: 1
                            )
                        )
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }

                // Quick NIP-25 reaction picker menu
                Menu {
                    ForEach(MessageInteractionCodec.quickReactionPalette, id: \.self) { emoji in
                        Button {
                            onToggleReaction(emoji)
                        } label: {
                            Text(verbatim: emoji)
                        }
                    }
                } label: {
                    Image(systemName: "face.smiling")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(palette.secondary)
                        .frame(width: 28, height: 24)
                        .background(palette.secondary.opacity(0.08))
                        .clipShape(Capsule())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .accessibilityLabel(String(localized: "place_feed.action.react", defaultValue: "React", comment: "Accessibility label for adding an emoji reaction to a post"))
            }

            Spacer(minLength: 0)
        }
    }
}

// MARK: - Timestamp Helpers

@MainActor
enum PlaceFeedTimestamp {
    static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    static func text(for date: Date, now: Date = Date()) -> String {
        if let days = Calendar.current.dateComponents([.day], from: date, to: now).day, days < 7 {
            return relativeFormatter.localizedString(for: date, relativeTo: now)
        }
        let sameYear = Calendar.current.isDate(date, equalTo: now, toGranularity: .year)
        return (sameYear ? absDateFormatter : absDateYearFormatter).string(from: date)
    }

    private static let absDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMM d")
        return f
    }()

    private static let absDateYearFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMM d, y")
        return f
    }()
}
