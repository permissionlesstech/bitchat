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
    let board: BoardManager
    let isTeleported: Bool
    let searchQuery: String
    let topContentInset: CGFloat
    let usesOverlayChrome: Bool
    /// Owned by the window: this view is rebuilt when the layout changes.
    @Bindable var draft: PlaceFeedDraft
    /// Optional injected manager for tests and previews; live use pools via `LocationNotesPool`.
    let injectedNotesManager: LocationNotesManager?

    @Environment(LocationChannelsModel.self) private var locationChannelsModel
    @Environment(\.appEnvironmentModels) private var appEnvironmentModels
    @Environment(\.appViewServices) private var viewServices
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var liveManager: LocationNotesManager?
    @State private var sort: PlaceFeedSort = .latest
    @State private var filter: PlaceFeedFilter = .all
    @State private var showPublicProfileSheet = false
    @State private var selectedThreadRoot: LocationNotesManager.Note?
    @State private var bottomComposerHeight: CGFloat = 0
    @State private var showPhotoPicker = false
    @State private var mediaUpload = PlaceFeedMediaUploadState()

    init(
        channel: GeohashChannel,
        senderNickname: String,
        board: BoardManager,
        draft: PlaceFeedDraft,
        isTeleported: Bool = false,
        searchQuery: String = "",
        topContentInset: CGFloat = 0,
        usesOverlayChrome: Bool = false,
        notesManager: LocationNotesManager? = nil
    ) {
        self.channel = channel
        self.senderNickname = senderNickname
        self.board = board
        self.draft = draft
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
                    expiry: $draft.expiry,
                    identityMode: $draft.identityMode,
                    showPublicProfileSheet: $showPublicProfileSheet,
                    selectedThreadRoot: $selectedThreadRoot,
                    bottomComposerHeight: $bottomComposerHeight,
                    showPhotoPicker: $showPhotoPicker,
                    pendingAttachments: $draft.attachments,
                    isUploadingMedia: $mediaUpload.isUploading,
                    mediaUploadError: $mediaUpload.error,
                    draft: draft.text,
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
            openDraft()
            reconcileManager()
        }
        .onChange(of: geohash) { _, newGeohash in
            mediaUpload.cancelActive(clearError: true)
            openDraft()
            selectedThreadRoot = nil
            appEnvironmentModels?.boardAlertsModel.markSeen(forScopes: [newGeohash])
            reconcileManager()
        }
        .onChange(of: draft.identityMode) { _, _ in
            // The running upload is signed by the previous identity. The
            // draft drops the photos that are already uploaded.
            mediaUpload.cancelActive(clearError: true)
        }
        .onChange(of: viewServices.nostrProfileStore.isPublicHandleEnabled) { _, _ in
            openDraft()
        }
        .onDisappear {
            mediaUpload.cancelActive()
            draft.resetIfEmpty()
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
        .sheet(isPresented: $showPhotoPicker) {
            PhotoLibraryPickerView { image in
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

    private func openDraft() {
        draft.open(geohash, isPublicHandleEnabled: viewServices.nostrProfileStore.isPublicHandleEnabled)
    }

    private func startMediaUpload(prepareData: @escaping @Sendable () async -> Data?) {
        let targetIdentityMode = draft.identityMode
        let usePublicHandle = targetIdentityMode == .publicHandle && viewServices.nostrProfileStore.isPublicHandleEnabled
        let targetGeohash = geohash
        let uploadGeneration = mediaUpload.begin()
        let identityBridge = viewServices.nostrIdentityBridge
        let blossomService = viewServices.blossomMediaService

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
                if usePublicHandle, let persistent = try identityBridge.getCurrentNostrIdentity() {
                    identity = persistent
                } else {
                    identity = try identityBridge.deriveIdentity(forGeohash: targetGeohash)
                }
                let attachment = try await blossomService.uploadImage(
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
                    guard draft.place == targetGeohash,
                          draft.identityMode == targetIdentityMode else {
                        _ = mediaUpload.finish(generation: uploadGeneration)
                        return
                    }
                    if mediaUpload.finish(generation: uploadGeneration),
                       draft.attachments.count < NostrProtocol.maxAttachmentsPerNote {
                        draft.attachments.append(attachment)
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
            viewServices.locationNotesPool.release(existing)
            liveManager = nil
        }
        liveManager = viewServices.locationNotesPool.acquire(geohash)
    }

    private func releaseLiveManager() {
        guard injectedNotesManager == nil, let existing = liveManager else { return }
        viewServices.locationNotesPool.release(existing)
        liveManager = nil
    }
}
