//
// PlaceFeedView.swift
// bitchat
//
// First-class Place Feed inside active Place rooms: persistent/expiring kind-1
// posts merged with offline mesh board notices, NIP-10 threaded replies,
// NIP-25 emoji reactions, NIP-13 PoW mining/scoring, and per-place unlinkable
// identities routed over GeoRelayDirectory (and Tor in Stealth Mode).
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

/// Generation-guarded lifecycle state for `PlaceFeedView` image uploads so a
/// cancelled preparation/upload task can never clear a newer upload's task or
/// busy indicator.
struct PlaceFeedMediaUploadState {
    private var generation: UInt64 = 0
    var isUploading = false
    var error: String?
    private(set) var task: Task<Void, Never>?

    mutating func begin() -> UInt64 {
        task?.cancel()
        generation &+= 1
        isUploading = true
        error = nil
        task = nil
        return generation
    }

    mutating func attach(_ task: Task<Void, Never>, for activeGeneration: UInt64) {
        guard generation == activeGeneration, isUploading else {
            task.cancel()
            return
        }
        self.task = task
    }

    mutating func cancelActive(clearError: Bool = false) {
        generation &+= 1
        task?.cancel()
        task = nil
        isUploading = false
        if clearError {
            error = nil
        }
    }

    @discardableResult
    mutating func finish(generation completedGeneration: UInt64, error: String? = nil) -> Bool {
        guard generation == completedGeneration else { return false }
        if let error {
            self.error = error
        }
        isUploading = false
        task = nil
        return true
    }
}

struct PlaceFeedView: View {
    let channel: GeohashChannel
    let senderNickname: String
    @ObservedObject var board: BoardManager
    let isTeleported: Bool
    let searchQuery: String
    let topContentInset: CGFloat
    let usesOverlayChrome: Bool
    /// Optional injected manager for tests and previews; live use pools via `LocationNotesPool`.
    let injectedNotesManager: LocationNotesManager?

    @Environment(LocationChannelsModel.self) private var locationChannelsModel
    @Environment(\.appEnvironmentModels) private var appEnvironmentModels
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var liveManager: LocationNotesManager?
    @State private var sort: PlaceFeedSort = .latest
    @State private var filter: PlaceFeedFilter = .all
    /// Lifetime until the post fades; starts at permanent `∞` (see `PostExpiry.lastUsed`).
    @State private var expiry: PostExpiry = PostExpiry.lastUsed(allowsPermanent: true)
    /// Owned here, not in the bar: the bar leaves the view when notes turn
    /// off or the feed disappears, and its own state would lose the text.
    @State private var draft = ComposerTextDraft()
    @State private var identityMode: PostingIdentityMode = .placePersona
    @State private var showPublicProfileSheet = false
    @State private var selectedThreadRoot: LocationNotesManager.Note?
    @State private var bottomComposerHeight: CGFloat = 0
    @State private var showPhotoPicker = false
    @State private var pendingAttachments: [NostrProtocol.MediaAttachment] = []
    @State private var mediaUpload = PlaceFeedMediaUploadState()

    init(
        channel: GeohashChannel,
        senderNickname: String,
        board: BoardManager,
        isTeleported: Bool = false,
        searchQuery: String = "",
        topContentInset: CGFloat = 0,
        usesOverlayChrome: Bool = false,
        notesManager: LocationNotesManager? = nil
    ) {
        self.channel = channel
        self.senderNickname = senderNickname
        self.board = board
        self.isTeleported = isTeleported
        self.searchQuery = searchQuery
        self.topContentInset = topContentInset
        self.usesOverlayChrome = usesOverlayChrome
        self.injectedNotesManager = notesManager
    }

    private var activeManager: LocationNotesManager? {
        injectedNotesManager ?? liveManager
    }

    private var geohash: String {
        channel.geohash.lowercased()
    }

    private var maxDraftLines: Int {
        dynamicTypeSize.isAccessibilitySize ? 5 : 3
    }

    var body: some View {
        Group {
            if let manager = activeManager {
                PlaceFeedContent(
                    channel: channel,
                    senderNickname: senderNickname,
                    board: board,
                    manager: manager,
                    isTeleported: isTeleported,
                    userTorEnabled: locationChannelsModel.userTorEnabled,
                    searchQuery: searchQuery,
                    topContentInset: topContentInset,
                    usesOverlayChrome: usesOverlayChrome,
                    sort: $sort,
                    filter: $filter,
                    expiry: $expiry,
                    identityMode: $identityMode,
                    showPublicProfileSheet: $showPublicProfileSheet,
                    selectedThreadRoot: $selectedThreadRoot,
                    bottomComposerHeight: $bottomComposerHeight,
                    showPhotoPicker: $showPhotoPicker,
                    pendingAttachments: $pendingAttachments,
                    isUploadingMedia: $mediaUpload.isUploading,
                    mediaUploadError: $mediaUpload.error,
                    draft: draft,
                    maxDraftLines: maxDraftLines
                )
            } else {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ThemedRootBackground())
            }
        }
        .onAppear {
            board.pruneExpired()
            appEnvironmentModels?.boardAlertsModel.markSeen(forScopes: [geohash])
            reconcileManager()
        }
        .onChange(of: geohash) { _, newGeohash in
            resetPendingMediaUploads()
            selectedThreadRoot = nil
            appEnvironmentModels?.boardAlertsModel.markSeen(forScopes: [newGeohash])
            reconcileManager()
        }
        .onChange(of: identityMode) { _, _ in
            // Blossom BUD-02 upload auth binds the uploaded blob's SHA-256 to
            // the signing identity; discard attachments uploaded under the
            // previous identity mode so switching personas never links them.
            resetPendingMediaUploads()
        }
        .onDisappear {
            mediaUpload.cancelActive()
            releaseLiveManager()
        }
        .sheet(item: $selectedThreadRoot) { rootNote in
            if let manager = activeManager {
                PlaceThreadSheet(
                    rootNote: rootNote,
                    geohash: geohash,
                    senderNickname: senderNickname,
                    isTeleported: isTeleported,
                    manager: manager
                )
            }
        }
        .sheet(isPresented: $showPublicProfileSheet) {
            PublicProfileSheet(defaultNickname: senderNickname)
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showPhotoPicker) {
            ImagePickerView(sourceType: .photoLibrary) { image in
                showPhotoPicker = false
                if let image {
                    uploadSelectedImage(image)
                }
            }
            .ignoresSafeArea()
        }
        #else
        .sheet(isPresented: $showPhotoPicker) {
            MacImagePickerView { url in
                showPhotoPicker = false
                if let url {
                    uploadSelectedImageURL(url)
                }
            }
        }
        #endif
    }

    #if os(iOS)
    private func uploadSelectedImage(_ image: UIImage) {
        guard !mediaUpload.isUploading else { return }
        startMediaUpload(prepareData: {
            await Task.detached(priority: .userInitiated) {
                image.jpegData(compressionQuality: 0.9)
            }.value
        })
    }
    #else
    nonisolated private static let maxLocalImageFileBytes: Int64 = 16 * 1024 * 1024

    private func uploadSelectedImageURL(_ url: URL) {
        guard !mediaUpload.isUploading else { return }
        startMediaUpload(prepareData: {
            await Task.detached(priority: .userInitiated) {
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                      let fileSize = attrs[.size] as? NSNumber,
                      fileSize.int64Value > 0,
                      fileSize.int64Value <= Self.maxLocalImageFileBytes else {
                    return nil
                }
                return try? Data(contentsOf: url)
            }.value
        })
    }
    #endif

    private func resetPendingMediaUploads() {
        mediaUpload.cancelActive(clearError: true)
        pendingAttachments.removeAll()
    }

    private func startMediaUpload(prepareData: @escaping @Sendable () async -> Data?) {
        let targetIdentityMode = identityMode
        let usePublicHandle = targetIdentityMode == .publicHandle && NostrProfileStore.shared.isPublicHandleEnabled
        let targetGeohash = geohash
        let uploadGeneration = mediaUpload.begin()

        let task = Task {
            let prepared = await prepareData()
            guard !Task.isCancelled else {
                await MainActor.run {
                    _ = mediaUpload.finish(generation: uploadGeneration)
                }
                return
            }
            guard let rawData = prepared else {
                await MainActor.run {
                    _ = mediaUpload.finish(generation: uploadGeneration)
                }
                return
            }
            do {
                let identity: NostrIdentity
                if usePublicHandle, let persistent = try NostrIdentityBridge.shared.getCurrentNostrIdentity() {
                    identity = persistent
                } else {
                    identity = try NostrIdentityBridge.shared.deriveIdentity(forGeohash: targetGeohash)
                }
                let attachment = try await BlossomMediaService.shared.uploadImage(
                    rawData: rawData,
                    senderIdentity: identity
                )
                guard !Task.isCancelled else {
                    await MainActor.run {
                        _ = mediaUpload.finish(generation: uploadGeneration)
                    }
                    return
                }
                await MainActor.run {
                    guard self.geohash == targetGeohash,
                          self.identityMode == targetIdentityMode else {
                        _ = mediaUpload.finish(generation: uploadGeneration)
                        return
                    }
                    if mediaUpload.finish(generation: uploadGeneration),
                       pendingAttachments.count < NostrProtocol.maxAttachmentsPerNote {
                        pendingAttachments.append(attachment)
                    }
                }
            } catch is CancellationError {
                await MainActor.run {
                    _ = mediaUpload.finish(generation: uploadGeneration)
                }
            } catch {
                await MainActor.run {
                    guard self.geohash == targetGeohash else {
                        _ = mediaUpload.finish(generation: uploadGeneration)
                        return
                    }
                    _ = mediaUpload.finish(generation: uploadGeneration, error: error.localizedDescription)
                }
            }
        }
        mediaUpload.attach(task, for: uploadGeneration)
    }

    private func reconcileManager() {
        guard injectedNotesManager == nil else { return }
        if let existing = liveManager {
            if existing.geohash == geohash {
                if existing.state == .idle {
                    existing.refresh()
                }
                return
            }
            LocationNotesPool.shared.release(existing)
            liveManager = nil
        }
        liveManager = LocationNotesPool.shared.acquire(geohash)
    }

    private func releaseLiveManager() {
        guard injectedNotesManager == nil, let existing = liveManager else { return }
        LocationNotesPool.shared.release(existing)
        liveManager = nil
    }
}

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
    let onBlockPubkey: (String) -> Void
    let onBlockBoardAuthor: (String) -> Void
    let onReportContent: (ContentReportReason) -> Void
    let onOpenThread: () -> Void
    let onToggleReaction: (String) -> Void
    let onDelete: () -> Void

    private let profileStore = NostrProfileStore.shared
    private let followsStore = NostrFollowsStore.shared

    var body: some View {
        let authorHex = item.nostrNote?.pubkey
        let postSourceGeohash = item.nostrNote?.geohash.trimmedOrNilIfEmpty ?? geohash
        let resolvedAuthor = item.nostrNote.map {
            profileStore.displayName(for: $0.pubkey, fallbackNickname: $0.nickname)
        } ?? item.author
        let resolvedNip05 = authorHex.flatMap { profileStore.profile(for: $0)?.nip05 }
        let resolvedTrust = authorHex.map { LocalWebOfTrustService.shared.trust(forNostrPubkey: $0) } ?? .none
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
            onBlockAuthor: {
                guard !isOwn else { return nil }
                if let hex = authorHex {
                    return {
                        LocalWebOfTrustService.shared.blockNostrAuthor(hex)
                        followsStore.unfollow(hex)
                        onBlockPubkey(hex.lowercased())
                    }
                }
                if let boardKey = item.boardAuthorSigningKeyHex {
                    return {
                        onBlockBoardAuthor(boardKey)
                    }
                }
                return nil
            }(),
            onReportContent: isOwn ? nil : onReportContent,
            onOpenThread: onOpenThread,
            onToggleReaction: onToggleReaction,
            onDelete: onDelete
        )
    }
}

private struct PlaceFeedContent: View {
    let channel: GeohashChannel
    let senderNickname: String
    @ObservedObject var board: BoardManager
    @ObservedObject var manager: LocationNotesManager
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

    private let profileStore = NostrProfileStore.shared
    @ObservedObject private var moderationStore = ContentModerationStore.shared
    @ThemedPalette private var palette
    @State private var blockedPubkeys: Set<String> = LocalWebOfTrustService.shared.blockedNostrPubkeys()
    @State private var selectedAuthorProfile: FeedAuthorProfileTarget?

    private var geohash: String { channel.geohash.lowercased() }

    private var mergedItems: [NoticeItem] {
        UnifiedNotices.merge(
            posts: board.posts(forGeohash: geohash),
            notes: manager.notes
        )
    }

    private var visibleItems: [NoticeItem] {
        PlaceFeedOrganizer.organize(
            items: mergedItems,
            sort: sort,
            filter: filter,
            query: searchQuery,
            blockedPubkeys: blockedPubkeys,
            blockedBoardAuthorKeys: moderationStore.blockedBoardAuthorKeys,
            hiddenItemIDs: moderationStore.reportedContentIDs,
            replyCount: { manager.replyCount(forRootID: $0) },
            reactionCount: { manager.totalReactionCount(forNoteID: $0) },
            isVouched: { item in
                guard let note = item.nostrNote else { return false }
                return LocalWebOfTrustService.shared.isTrustedAuthor(note.pubkey)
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
        let items = visibleItems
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
                            replyCount: item.nostrNote.map { manager.replyCount(forRootID: $0.id) } ?? 0,
                            reactions: item.nostrNote.map { manager.reactions(forNoteID: $0.id) } ?? [],
                            onSelectAuthorProfile: { selectedAuthorProfile = $0 },
                            onBlockPubkey: { blockedPubkeys.insert($0) },
                            onBlockBoardAuthor: { moderationStore.blockBoardAuthor(signingKeyHex: $0) },
                            onReportContent: { reason in
                                moderationStore.reportAndHideContent(id: item.id, reason: reason)
                            },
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
        .onAppear {
            blockedPubkeys = LocalWebOfTrustService.shared.blockedNostrPubkeys()
        }
        .onReceive(NotificationCenter.default.publisher(for: SecureIdentityStateManager.blockedUsersDidChangeNotification)) { _ in
            blockedPubkeys = LocalWebOfTrustService.shared.blockedNostrPubkeys()
        }
        .sheet(item: $selectedAuthorProfile) { target in
            FeedAuthorProfileSheet(target: target) {
                blockedPubkeys.insert(target.pubkeyHex.lowercased())
            }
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
                                    .font(.system(size: 10, weight: .semibold))
                            } else if option == .verifiedPoW {
                                Image(systemName: "bolt.shield.fill")
                                    .font(.system(size: 10, weight: .semibold))
                            } else if option == .vouched {
                                Image(systemName: "checkmark.seal.fill")
                                    .font(.system(size: 10, weight: .semibold))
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
                            .font(.system(size: 10, weight: .semibold))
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
    }

    private var emptyStateCard: some View {
        VStack(spacing: 10) {
            Image(systemName: isFiltering ? "line.3.horizontal.decrease.circle" : "text.bubble")
                .font(.system(size: 24, weight: .medium))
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

/// Isolated composer child view so typing in the Place Feed text field never
/// invalidates `PlaceFeedView`/`PlaceFeedContent` or re-runs `UnifiedNotices.merge`
/// and `PlaceFeedOrganizer.organize` on every keystroke.
private struct PlaceFeedComposerBar: View {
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
                            .font(.system(size: 10, weight: .semibold))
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
                            .font(.system(size: 9, weight: .semibold))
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
                            .font(.system(size: 11, weight: .semibold))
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
                                .font(.system(size: 13))
                                .foregroundColor(palette.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "common.clear", defaultValue: "Clear", comment: "Remove attached photos"))
                        .accessibilityHint(Text(verbatim: "Removes attached photos from this post"))
                    } else if let mediaUploadError {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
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
                                .font(.system(size: 13))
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
                        .font(.system(size: 17, weight: .medium))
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
                            .font(.system(size: 26, weight: .medium))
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

private struct FeedComposerHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
