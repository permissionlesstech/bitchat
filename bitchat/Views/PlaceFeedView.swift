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

#if !os(iOS)
/// Reads the image file a user picked for a Place Feed upload.
enum PlaceFeedLocalImageFile {
    static let maxBytes: Int64 = 16 * 1024 * 1024

    /// Throws `BlossomMediaError.payloadTooLarge` for a file above `maxBytes`,
    /// and `.invalidImage` for a file that is empty or cannot be read. A file
    /// above the limit is not read.
    static func load(from url: URL) throws -> Data {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
              fileSize > 0 else {
            throw BlossomMediaError.invalidImage
        }
        guard fileSize <= maxBytes else {
            throw BlossomMediaError.payloadTooLarge
        }
        guard let data = try? Data(contentsOf: url) else {
            throw BlossomMediaError.invalidImage
        }
        return data
    }
}
#endif

struct PlaceFeedView: View {
    let channel: GeohashChannel
    let senderNickname: String
    let board: BoardManager
    let isTeleported: Bool
    let searchQuery: String
    let topContentInset: CGFloat
    let usesOverlayChrome: Bool
    /// Optional injected manager for tests and previews; live use pools via `LocationNotesPool`.
    let injectedNotesManager: LocationNotesManager?

    @Environment(LocationChannelsModel.self) private var locationChannelsModel
    @Environment(\.appEnvironmentModels) private var appEnvironmentModels
    @Environment(\.appViewServices) private var viewServices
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
            let jpeg = await Task.detached(priority: .userInitiated) {
                image.jpegData(compressionQuality: 0.9)
            }.value
            guard let jpeg else { throw BlossomMediaError.invalidImage }
            return jpeg
        })
    }
    #else
    private func uploadSelectedImageURL(_ url: URL) {
        guard !mediaUpload.isUploading else { return }
        startMediaUpload(prepareData: {
            try await Task.detached(priority: .userInitiated) {
                try PlaceFeedLocalImageFile.load(from: url)
            }.value
        })
    }
    #endif

    private func resetPendingMediaUploads() {
        mediaUpload.cancelActive(clearError: true)
        pendingAttachments.removeAll()
    }

    /// `prepareData` throws when the picked image cannot be used. The error
    /// shows in the composer like an upload error.
    private func startMediaUpload(prepareData: @escaping @Sendable () async throws -> Data) {
        let targetIdentityMode = identityMode
        let usePublicHandle = targetIdentityMode == .publicHandle && viewServices.nostrProfileStore.isPublicHandleEnabled
        let targetGeohash = geohash
        let uploadGeneration = mediaUpload.begin()
        let identityBridge = viewServices.nostrIdentityBridge
        let blossomService = viewServices.blossomMediaService

        let task = Task {
            do {
                let rawData = try await prepareData()
                guard !Task.isCancelled else {
                    await MainActor.run {
                        _ = mediaUpload.finish(generation: uploadGeneration)
                    }
                    return
                }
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
