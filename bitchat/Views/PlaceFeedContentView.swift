//
// PlaceFeedContentView.swift
// bitchat
//

import SwiftUI

// MARK: - Observed Feed Body

/// Leaf row wrapper isolating per-author `NostrProfileStore` and `NostrFollowsStore`
/// observation from `PlaceFeedContent`, so incoming kind-0 profiles or follow
/// toggles never invalidate the parent list or re-run `UnifiedNotices.merge` /
/// `PlaceFeedOrganizer.organize` across all 500 posts.
private struct PlaceFeedPostRow: View {
    let item: NoticeItem
    let geohash: String
    let isOwn: Bool
    let replyCount: Int
    let reactions: [AggregatedReaction]
    let onSelectAuthorProfile: (FeedAuthorProfileTarget) -> Void
    let onOpenThread: () -> Void
    let onToggleReaction: (String) -> Void
    let onDelete: () -> Void

    @Environment(\.appViewServices) private var viewServices

    private var profileStore: NostrProfileStore { viewServices.nostrProfileStore }
    private var followsStore: NostrFollowsStore { viewServices.nostrFollowsStore }
    private var webOfTrust: LocalWebOfTrustService { viewServices.localWebOfTrustService }

    var body: some View {
        let authorHex = item.nostrNote?.pubkey
        let postSourceGeohash = item.nostrNote?.geohash.trimmedOrNilIfEmpty ?? geohash
        let resolvedAuthor = item.nostrNote.map {
            profileStore.displayName(for: $0.pubkey, fallbackNickname: $0.nickname)
        } ?? item.author
        let resolvedNip05 = authorHex.flatMap { profileStore.profile(for: $0)?.nip05 }
        let resolvedTrust = authorHex.map { webOfTrust.trust(forNostrPubkey: $0) } ?? .none
        PlaceFeedPostCard(
            item: item,
            isOwn: isOwn,
            replyCount: replyCount,
            reactions: reactions,
            authorDisplayName: resolvedAuthor,
            authorNip05: resolvedNip05,
            authorTrust: resolvedTrust,
            isFollowingAuthor: authorHex.map { followsStore.isFollowing($0) } ?? false,
            onTapAuthor: authorHex.map { hex in
                {
                    onSelectAuthorProfile(FeedAuthorProfileTarget(
                        pubkeyHex: hex,
                        fallbackNickname: item.nostrNote?.nickname,
                        sourceGeohash: postSourceGeohash,
                        isOwn: isOwn
                    ))
                }
            },
            onToggleFollow: (!isOwn && authorHex != nil) ? {
                guard let hex = authorHex else { return }
                let alias = profileStore.displayName(for: hex, fallbackNickname: item.nostrNote?.nickname)
                followsStore.toggleFollow(
                    hex,
                    alias: alias,
                    sourceGeohash: postSourceGeohash
                )
                if followsStore.isFollowing(hex) {
                    profileStore.ensureProfiles(for: [hex])
                }
            } : nil,
            onBlockAuthor: (!isOwn && authorHex != nil) ? {
                guard let hex = authorHex else { return }
                webOfTrust.blockNostrAuthor(hex)
                followsStore.unfollow(hex)
            } : nil,
            onOpenThread: onOpenThread,
            onToggleReaction: onToggleReaction,
            onDelete: onDelete
        )
    }
}

struct PlaceFeedContent: View {
    let channel: GeohashChannel
    let senderNickname: String
    let board: BoardManager
    let manager: LocationNotesManager
    let isTeleported: Bool
    let userTorEnabled: Bool
    let searchQuery: String
    let topContentInset: CGFloat
    let usesOverlayChrome: Bool
    @Binding var sort: PlaceFeedSort
    @Binding var filter: PlaceFeedFilter
    @Binding var expiry: PostExpiry
    @Binding var identityMode: PostingIdentityMode
    @Binding var showPublicProfileSheet: Bool
    @Binding var selectedThreadRoot: LocationNotesManager.Note?
    @Binding var bottomComposerHeight: CGFloat
    @Binding var showPhotoPicker: Bool
    @Binding var pendingAttachments: [NostrProtocol.MediaAttachment]
    @Binding var isUploadingMedia: Bool
    @Binding var mediaUploadError: String?
    let draft: ComposerTextDraft
    let maxDraftLines: Int

    @Environment(\.appViewServices) private var viewServices
    @ThemedPalette private var palette
    @State private var selectedAuthorProfile: FeedAuthorProfileTarget?

    private var profileStore: NostrProfileStore { viewServices.nostrProfileStore }
    private var webOfTrust: LocalWebOfTrustService { viewServices.localWebOfTrustService }

    private var geohash: String { channel.geohash.lowercased() }

    private var mergedItems: [NoticeItem] {
        UnifiedNotices.merge(
            posts: board.posts(forGeohash: geohash),
            notes: manager.notes
        )
    }

    private func visibleItems(excluding blockedPubkeys: Set<String>) -> [NoticeItem] {
        PlaceFeedOrganizer.organize(
            items: mergedItems,
            sort: sort,
            filter: filter,
            query: searchQuery,
            blockedPubkeys: blockedPubkeys,
            replyCount: { manager.replyCount(forRootID: $0, excludingAuthors: blockedPubkeys) },
            reactionCount: { manager.totalReactionCount(forNoteID: $0) },
            isVouched: { item in
                guard let note = item.nostrNote else { return false }
                return webOfTrust.isTrustedAuthor(note.pubkey)
            }
        )
    }

    private var isFiltering: Bool {
        filter != .all || !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var showEmptyState: Bool {
        manager.initialLoadComplete
            && manager.state != .loading
            && manager.state != .connecting
    }

    private var composerIdentityLabel: String {
        if identityMode == .publicHandle, profileStore.isPublicHandleEnabled {
            let handle = profileStore.ownProfile.displayName.trimmedOrNilIfEmpty ?? senderNickname.trimmedOrNilIfEmpty ?? "anon"
            return "@\(handle)"
        }
        let base = senderNickname.trimmedOrNilIfEmpty ?? "anon"
        if let suffix = manager.ownIdentitySuffix {
            return "\(base)#\(suffix)"
        }
        return base
    }

    var body: some View {
        if usesOverlayChrome {
            scrollList
                .contentMargins(.top, topContentInset, for: .scrollContent)
                .contentMargins(.top, topContentInset, for: .scrollIndicators)
                .contentMargins(.bottom, max(bottomComposerHeight, 96), for: .scrollContent)
                .contentMargins(.bottom, max(bottomComposerHeight, 96), for: .scrollIndicators)
                .overlay(alignment: .bottom) {
                    composer
                        .background(
                            GeometryReader { proxy in
                                Color.clear.preference(key: FeedComposerHeightKey.self, value: proxy.size.height)
                            }
                        )
                }
                .onPreferenceChange(FeedComposerHeightKey.self) { height in
                    if abs(bottomComposerHeight - height) > 0.5 {
                        bottomComposerHeight = height
                    }
                }
        } else {
            VStack(spacing: 0) {
                scrollList
                composer
            }
        }
    }

    private var scrollList: some View {
        let blockedPubkeys = webOfTrust.blockedNostrPubkeys()
        let items = visibleItems(excluding: blockedPubkeys)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                filterBar
                statusRows

                if items.isEmpty {
                    if showEmptyState {
                        emptyStateCard
                    }
                } else {
                    ForEach(items) { item in
                        let own = isOwn(item)
                        PlaceFeedPostRow(
                            item: item,
                            geohash: geohash,
                            isOwn: own,
                            replyCount: item.nostrNote.map { manager.replyCount(forRootID: $0.id, excludingAuthors: blockedPubkeys) } ?? 0,
                            reactions: item.nostrNote.map { manager.reactions(forNoteID: $0.id) } ?? [],
                            onSelectAuthorProfile: { selectedAuthorProfile = $0 },
                            onOpenThread: {
                                if let note = item.nostrNote {
                                    selectedThreadRoot = note
                                }
                            },
                            onToggleReaction: { emoji in
                                if let note = item.nostrNote {
                                    manager.toggleReaction(emoji: emoji, on: note)
                                }
                            },
                            onDelete: {
                                delete(item)
                            }
                        )
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            manager.refresh()
        }
        .sheet(item: $selectedAuthorProfile) { target in
            FeedAuthorProfileSheet(target: target)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemedRootBackground())
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                // Sort pills
                ForEach(PlaceFeedSort.allCases) { option in
                    let isSelected = sort == option
                    Button {
                        sort = option
                    } label: {
                        Text(sortTitle(option))
                            .bitchatFont(size: 12, weight: isSelected ? .semibold : .medium)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(isSelected ? palette.accent : palette.cardBackground)
                            .foregroundColor(isSelected ? palette.accentForeground : palette.secondary)
                            .overlay(
                                Capsule().stroke(isSelected ? Color.clear : palette.cardBorder, lineWidth: 1)
                            )
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Rectangle()
                    .fill(palette.divider)
                    .frame(width: 1, height: 16)
                    .padding(.horizontal, 2)

                // Signal filter pills
                ForEach(PlaceFeedFilter.allCases) { option in
                    let isSelected = filter == option
                    Button {
                        filter = option
                    } label: {
                        HStack(spacing: 4) {
                            if option == .localOnly {
                                Image(systemName: "location.fill")
                                    .font(.bitchatSystem(size: 10, weight: .semibold))
                            } else if option == .verifiedPoW {
                                Image(systemName: "bolt.shield.fill")
                                    .font(.bitchatSystem(size: 10, weight: .semibold))
                            } else if option == .vouched {
                                Image(systemName: "checkmark.seal.fill")
                                    .font(.bitchatSystem(size: 10, weight: .semibold))
                            }
                            Text(filterTitle(option))
                                .bitchatFont(size: 12, weight: isSelected ? .semibold : .medium)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(isSelected ? palette.locationAccent.opacity(0.18) : palette.cardBackground)
                        .foregroundColor(isSelected ? palette.locationAccent : palette.secondary)
                        .overlay(
                            Capsule().stroke(isSelected ? palette.locationAccent.opacity(0.45) : palette.cardBorder, lineWidth: 1)
                        )
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }

                if userTorEnabled {
                    HStack(spacing: 3) {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.bitchatSystem(size: 10, weight: .semibold))
                        Text(String(localized: "place_feed.badge.tor", defaultValue: "Tor", comment: "Indicator that Place Feed traffic is routed over Tor"))
                            .bitchatFont(size: 11, weight: .semibold)
                    }
                    .foregroundColor(palette.locationAccent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(palette.locationAccent.opacity(0.12))
                    .clipShape(Capsule())
                }
            }
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private var statusRows: some View {
        if manager.state == .loading && !manager.initialLoadComplete {
            HStack(spacing: 10) {
                ProgressView()
                Text(String(localized: "location_notes.loading_notes"))
                    .bitchatFont(size: 12)
                    .foregroundColor(palette.secondary)
                Spacer()
            }
            .padding(.vertical, 6)
        } else if manager.state == .connecting {
            HStack(spacing: 10) {
                ProgressView()
                Text(String(localized: "location_notes.connecting_relays"))
                    .bitchatFont(size: 12)
                    .foregroundColor(palette.secondary)
                Spacer()
            }
            .padding(.vertical, 6)
        } else if manager.state == .noRelays {
            ThemedCard {
                Text(String(localized: "location_notes.no_relays_nearby"))
                    .bitchatFont(size: 13, weight: .semibold)
                    .foregroundColor(palette.primary)
                Text(String(localized: "location_notes.relays_retry_hint"))
                    .bitchatFont(size: 12)
                    .foregroundColor(palette.secondary)
                Button(String(localized: "location_notes.action.retry")) {
                    manager.refresh()
                }
                .bitchatFont(size: 12, weight: .semibold)
                .foregroundColor(palette.accent)
                .buttonStyle(.plain)
            }
        } else if let error = manager.errorMessage {
            ThemedCard {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(palette.alertRed)
                        .font(.bitchatSystem(size: 12))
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
    }

    private var emptyStateCard: some View {
        VStack(spacing: 10) {
            Image(systemName: isFiltering ? "line.3.horizontal.decrease.circle" : "text.bubble")
                .font(.bitchatSystem(size: 24, weight: .medium))
                .foregroundColor(palette.secondary)
                .frame(width: 52, height: 52)
                .background(palette.cardBackground)
                .clipShape(Circle())
            Text(
                isFiltering
                    ? String(localized: "place_feed.empty.filtered_title", defaultValue: "No matching posts", comment: "Empty state title when feed filters or search hide all posts")
                    : String(localized: "place_feed.empty.title", defaultValue: "No posts here yet", comment: "Empty state title for a Place Feed with no posts")
            )
            .bitchatFont(size: 15, weight: .semibold)
            .foregroundColor(palette.primary)
            Text(
                isFiltering
                    ? String(localized: "place_feed.empty.filtered_subtitle", defaultValue: "Try clearing your filter or search query.", comment: "Empty state hint when feed filters hide all posts")
                    : String(localized: "place_feed.empty.subtitle", defaultValue: "Start the local timeline for this place. Posts are signed with an unlinkable per-place identity.", comment: "Empty state subtitle explaining per-place pseudonymous posting")
            )
            .bitchatFont(size: 13)
            .foregroundColor(palette.secondary)
            .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .padding(.horizontal, 24)
    }

    private var composer: some View {
        PlaceFeedComposerBar(
            composerIdentityLabel: composerIdentityLabel,
            isPublicHandleActive: identityMode == .publicHandle && profileStore.isPublicHandleEnabled,
            isTeleported: isTeleported,
            isSending: manager.isSending,
            maxDraftLines: maxDraftLines,
            draft: draft,
            expiry: $expiry,
            pendingAttachments: $pendingAttachments,
            isUploadingMedia: isUploadingMedia,
            mediaUploadError: $mediaUploadError,
            onToggleIdentity: {
                if identityMode == .placePersona {
                    if profileStore.isPublicHandleEnabled {
                        identityMode = .publicHandle
                    } else {
                        showPublicProfileSheet = true
                    }
                } else {
                    identityMode = .placePersona
                }
            },
            onAttachPhoto: { showPhotoPicker = true },
            onSubmit: { content in submitPost(content) }
        )
    }

    private func submitPost(_ content: String) -> Bool {
        let activeMode: PostingIdentityMode = (identityMode == .publicHandle && profileStore.isPublicHandleEnabled)
            ? .publicHandle
            : .placePersona
        let postNickname = activeMode == .publicHandle
            ? (profileStore.ownProfile.displayName.trimmedOrNilIfEmpty ?? senderNickname)
            : senderNickname

        if expiry.isPermanent || activeMode == .publicHandle || !pendingAttachments.isEmpty {
            let expiresAt = expiry.expirationDate()
            if manager.sendFeedPost(
                content: content,
                nickname: postNickname,
                expiresAt: expiresAt,
                urgent: false,
                teleported: isTeleported,
                replyTo: nil,
                identityMode: activeMode,
                attachments: pendingAttachments
            ) {
                pendingAttachments.removeAll()
                return true
            }
            return false
        } else {
            // Expiring per-place post: bridges to both mesh board (when nearby) and Nostr with NIP-40 expiry.
            let expiresAt = expiry.expirationDate()
            if isTeleported {
                return manager.sendFeedPost(
                    content: content,
                    nickname: senderNickname,
                    expiresAt: expiresAt,
                    urgent: false,
                    teleported: true,
                    replyTo: nil,
                    identityMode: .placePersona
                )
            } else {
                guard let lifetime = expiry.duration else { return false }
                return board.createPost(
                    content: content,
                    geohash: geohash,
                    urgent: false,
                    lifetime: lifetime,
                    nickname: senderNickname
                )
            }
        }
    }

    private func isOwn(_ item: NoticeItem) -> Bool {
        switch item.source {
        case .board(let post):
            return board.isOwnPost(post)
        case .nostr(let note):
            return manager.isOwnNote(note)
        }
    }

    private func delete(_ item: NoticeItem) {
        switch item.source {
        case .board(let post):
            board.deletePost(post, notesManager: manager)
        case .nostr(let note):
            manager.delete(note: note)
        }
    }

    private func sortTitle(_ option: PlaceFeedSort) -> String {
        switch option {
        case .latest:
            return String(localized: "place_feed.sort.latest", defaultValue: "Latest", comment: "Sort option showing newest posts first in Place Feed")
        case .top:
            return String(localized: "place_feed.sort.top", defaultValue: "Top", comment: "Sort option ranking posts by replies, reactions, and PoW in Place Feed")
        }
    }

    private func filterTitle(_ option: PlaceFeedFilter) -> String {
        switch option {
        case .all:
            return String(localized: "place_feed.filter.all", defaultValue: "All", comment: "Filter option showing all Place Feed posts")
        case .localOnly:
            return String(localized: "place_feed.filter.local_only", defaultValue: "On-site", comment: "Filter option hiding remotely teleported posts")
        case .verifiedPoW:
            return String(localized: "place_feed.filter.pow", defaultValue: "PoW", comment: "Filter option showing posts backed by NIP-13 proof of work or mesh")
        case .vouched:
            return String(localized: "place_feed.filter.vouched", defaultValue: "Vouched", comment: "Filter option showing posts from in-person verified or vouched authors")
        }
    }
}
