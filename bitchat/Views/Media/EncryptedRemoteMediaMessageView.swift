//
// EncryptedRemoteMediaMessageView.swift
// bitchat
//
// Downloads, SHA-256 verifies, and locally AES-256-GCM decrypts private
// Blossom media attachments inside 1:1 DMs and hybrid encrypted groups, then
// renders them with the existing photo reveal and voice-note waveform views.
// In Stealth Mode or RAM-only ephemeral conversations (`duration == 0`),
// decrypted bytes stay strictly in RAM and never touch `Library/Caches`.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import AVFoundation
import BitFoundation
import BitLogger
import Observation
import SwiftUI

struct EncryptedRemoteMediaMessageView: View {
    @Environment(\.appViewServices) private var viewServices
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var theme
    @Environment(\.openImagePreview) private var openImagePreview
    @ThemedPalette private var palette
    @Environment(ConversationUIModel.self) private var conversationUIModel
    @Environment(PrivateConversationModel.self) private var privateConversationModel: PrivateConversationModel?

    let message: BitchatMessage
    let descriptor: EncryptedRemoteMediaDescriptor
    let privatePeer: PeerID?
    let groupPosition: MessageGroupPosition

    struct LoadState: Equatable {
        var descriptorHash: String?
        var localURL: URL?
        var inMemoryData: Data?
        var isInMemoryImageBlurred = true
        var loadError: String?

        @discardableResult
        mutating func syncCachedState(
            for descriptor: EncryptedRemoteMediaDescriptor,
            isRAMOnly: Bool,
            isFromMe: Bool,
            lookupDiskURL: (EncryptedRemoteMediaDescriptor) -> URL? = BlossomMediaService.cachedDecryptedFileURL(for:),
            lookupEphemeralData: (EncryptedRemoteMediaDescriptor) -> Data? = BlossomMediaService.cachedEphemeralPlaintext(for:)
        ) -> Bool {
            let descriptorChanged = descriptorHash != descriptor.h
            if descriptorChanged {
                descriptorHash = descriptor.h
                localURL = nil
                inMemoryData = nil
                isInMemoryImageBlurred = !isFromMe
                loadError = nil
            }
            if isRAMOnly {
                localURL = nil
                if inMemoryData == nil {
                    inMemoryData = lookupEphemeralData(descriptor)
                }
                return descriptorChanged
            }
            if localURL == nil {
                localURL = lookupDiskURL(descriptor)
            }
            if localURL != nil {
                inMemoryData = nil
                return descriptorChanged
            }
            if inMemoryData == nil {
                inMemoryData = lookupEphemeralData(descriptor)
            }
            return descriptorChanged
        }
    }

    @State private var loadState = LoadState()
    @State private var inMemoryImage: ImageDownsampler.PlatformImage?
    @State private var loadingDescriptorHash: String?
    @State private var showDeliveryDetail = false

    private var deliveryStatus: DeliveryStatus { message.deliveryStatus }

    private var isLoadingCurrentDescriptor: Bool {
        loadingDescriptorHash == descriptor.h
    }

    init(
        message: BitchatMessage,
        descriptor: EncryptedRemoteMediaDescriptor,
        privatePeer: PeerID?,
        groupPosition: MessageGroupPosition = .standalone
    ) {
        self.message = message
        self.descriptor = descriptor
        self.privatePeer = privatePeer
        self.groupPosition = groupPosition
    }

    private var isRAMOnlyConversation: Bool {
        if !PrivacyModeSettings.persistPrivateHistory {
            return true
        }
        if let privatePeer,
           privateConversationModel?.allowsEncryptedMediaDiskCache(for: privatePeer) == false {
            return true
        }
        return false
    }

    private func isTrustedConversationPeer() -> Bool {
        guard let peer = privatePeer else { return false }
        if peer.isGeoDM || peer.isGeoChat {
            return false
        }
        if peer.isGroup {
            guard let model = privateConversationModel,
                  let group = model.group(for: peer) else {
                return false
            }
            if group.creatorFingerprint == model.myNoiseFingerprint
                || model.groupStore.isLocallyParticipated(groupID: group.groupID) {
                return true
            }
            if viewServices.favoritesPersistenceService.favorite(forFingerprint: group.creatorFingerprint)?.relationship.isFavorite == true {
                return true
            }
            return false
        }
        if let noiseKey = peer.noiseKey,
           viewServices.favoritesPersistenceService.isFavorite(noiseKey) {
            return true
        }
        if viewServices.favoritesPersistenceService.getFavoriteStatus(forPeerID: peer.toShort())?.isFavorite == true {
            return true
        }
        if let header = privateConversationModel?.selectedHeaderState,
           (header.conversationPeerID == peer || header.headerPeerID == peer || header.headerPeerID == peer.toShort()),
           header.isVerified {
            return true
        }
        return false
    }

    var body: some View {
        let isFromMe = conversationUIModel.isSentByCurrentUser(message)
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
                            MessageSenderHeaderView(message: message, privatePeer: privatePeer)
                        }

                        attachmentBody(isFromMe: isFromMe)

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
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .center, spacing: 4) {
                        if conversationUIModel.showsVerifiedSeal(for: message, in: privatePeer) {
                            MessageLeadingBadges(showsVerifiedSeal: true)
                        }
                        Text(conversationUIModel.formatMessageHeader(message, colorScheme: colorScheme, theme: theme))
                            .fixedSize(horizontal: false, vertical: true)
                        Text(verbatim: "[\(message.formattedTimestamp)]")
                            .bitchatFont(size: 10)
                            .foregroundColor(Color.gray.opacity(0.7))
                            .fixedSize()
                        Spacer(minLength: 4)
                        if showsDeliveryStatus {
                            MessageDeliveryStatusButton(status: deliveryStatus, showDetail: $showDeliveryDetail)
                        }
                    }
                    if showsDeliveryStatus {
                        MessageDeliveryDetailCaption(status: deliveryStatus, showDetail: showDeliveryDetail)
                    }
                    attachmentBody(isFromMe: isFromMe)
                }
            }
        }
        .padding(.vertical, theme.usesGlassChrome ? 0 : 4)
        .task(id: descriptor.h) {
            let targetHash = descriptor.h
            let ramOnly = isRAMOnlyConversation
            let descriptorChanged = loadState.syncCachedState(
                for: descriptor,
                isRAMOnly: ramOnly,
                isFromMe: isFromMe
            )
            if descriptorChanged {
                inMemoryImage = nil
            }
            #if os(macOS)
            if !ramOnly, let cachedURL = loadState.localURL {
                if descriptor.isAudio {
                    let decrypted = await Task.detached(priority: .userInitiated) {
                        BlossomMediaService.readCachedDecryptedData(at: cachedURL)
                    }.value
                    guard !Task.isCancelled, loadState.descriptorHash == targetHash else { return }
                    if let decrypted {
                        loadState.inMemoryData = decrypted
                        return
                    }
                    // Unreadable or rotated encrypted cache file: clear and fall through.
                    loadState.localURL = nil
                } else {
                    return
                }
            }
            #else
            if !ramOnly, loadState.localURL != nil {
                return
            }
            #endif
            if let existingMem = loadState.inMemoryData {
                if descriptor.isImage, inMemoryImage == nil {
                    loadState.isInMemoryImageBlurred = !isFromMe
                    let decoded = await Task.detached(priority: .userInitiated) {
                        BlossomMediaService.decodeInMemoryImage(from: existingMem)
                    }.value
                    guard !Task.isCancelled, loadState.descriptorHash == targetHash else { return }
                    inMemoryImage = decoded
                }
                return
            }
            guard EncryptedRemoteMedia.allowsAutomaticFetch(
                message: message,
                privatePeer: privatePeer,
                isSentByCurrentUser: isFromMe,
                isTrustedPeer: isTrustedConversationPeer()
            ) else {
                return
            }
            await loadIfNeeded(isFromMe: isFromMe)
        }
        .onDisappear {
            if isRAMOnlyConversation {
                loadState.inMemoryData = nil
                inMemoryImage = nil
                BlossomMediaService.clearEphemeralPlaintext(for: descriptor)
            }
        }
        .onChange(of: deliveryStatus) {
            if showDeliveryDetail {
                showDeliveryDetail = false
            }
        }
    }

    @ViewBuilder
    private func attachmentBody(isFromMe: Bool) -> some View {
        let isCurrentDescriptor = loadState.descriptorHash == descriptor.h
        let currentLocalURL = isCurrentDescriptor ? loadState.localURL : nil
        let currentInMemoryData = isCurrentDescriptor ? loadState.inMemoryData : nil
        let currentLoadError = isCurrentDescriptor ? loadState.loadError : nil

        if let localURL = currentLocalURL, !isRAMOnlyConversation {
            if descriptor.isAudio {
                #if os(macOS)
                if let inMemoryData = currentInMemoryData {
                    EphemeralDataVoiceNoteView(data: inMemoryData)
                } else {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(String(localized: "media.encrypted.loading_voice", defaultValue: "Decrypting voice note…", comment: "Loading indicator for encrypted remote voice note"))
                            .bitchatFont(size: 13)
                            .foregroundColor(palette.secondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(palette.cardBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(palette.cardBorder, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                #else
                VoiceNoteView(
                    url: localURL,
                    isSending: false,
                    sendProgress: nil,
                    isLive: false,
                    onCancel: nil
                )
                #endif
            } else if descriptor.isImage {
                BlockRevealImageView(
                    url: localURL,
                    revealProgress: nil,
                    isSending: false,
                    onCancel: nil,
                    initiallyBlurred: !isFromMe,
                    onOpen: { openImagePreview(localURL) },
                    onDelete: nil
                )
                .frame(maxWidth: 280)
            } else {
                genericPlaceholder(
                    icon: "doc.fill",
                    label: descriptor.n
                )
            }
        } else if let inMemoryData = currentInMemoryData {
            if descriptor.isAudio {
                EphemeralDataVoiceNoteView(data: inMemoryData)
            } else if descriptor.isImage, let image = inMemoryImage {
                ephemeralImageView(image: image)
                    .frame(maxWidth: 280)
            } else {
                genericPlaceholder(
                    icon: "doc.fill",
                    label: descriptor.n
                )
            }
        } else if isLoadingCurrentDescriptor {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(
                    descriptor.isAudio
                        ? String(localized: "media.encrypted.loading_voice", defaultValue: "Decrypting voice note…", comment: "Loading indicator for encrypted remote voice note")
                        : (descriptor.isImage
                            ? String(localized: "media.encrypted.loading_photo", defaultValue: "Decrypting photo…", comment: "Loading indicator for encrypted remote photo")
                            : String(localized: "media.encrypted.loading_file", defaultValue: "Decrypting file…", comment: "Loading indicator for encrypted remote file"))
                )
                .bitchatFont(size: 13)
                .foregroundColor(palette.secondary)
            }
            .accessibilityElement(children: .combine)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(palette.cardBackground)
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(palette.cardBorder, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        } else {
            Button {
                Task { await loadIfNeeded(force: true, isFromMe: isFromMe) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: currentLoadError == nil ? "arrow.down.circle.fill" : "arrow.clockwise.circle.fill")
                        .font(.bitchatSystem(size: 16, weight: .semibold))
                        .foregroundColor(palette.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            descriptor.isAudio
                                ? String(localized: "media.encrypted.retry_voice", defaultValue: "Tap to load encrypted voice note", comment: "Tap-to-load or retry label for encrypted remote voice note")
                                : (descriptor.isImage
                                    ? String(localized: "media.encrypted.retry_photo", defaultValue: "Tap to load encrypted photo", comment: "Tap-to-load or retry label for encrypted remote photo")
                                    : String(localized: "media.encrypted.retry_file", defaultValue: "Tap to load encrypted file", comment: "Tap-to-load or retry label for encrypted remote file"))
                        )
                        .bitchatFont(size: 13, weight: .medium)
                        .foregroundColor(palette.primary)
                        if let currentLoadError {
                            Text(verbatim: currentLoadError)
                                .bitchatFont(size: 11)
                                .foregroundColor(palette.secondary)
                                .lineLimit(2)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(palette.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(palette.cardBorder, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func ephemeralImageView(image: ImageDownsampler.PlatformImage) -> some View {
        let aspectRatio = max(0.25, min(4.0, image.size.height > 0 ? image.size.width / image.size.height : 1.0))
        Button {
            if loadState.isInMemoryImageBlurred {
                loadState.isInMemoryImageBlurred = false
            }
        } label: {
            Image(platformImage: image)
                .resizable()
                .aspectRatio(aspectRatio, contentMode: .fit)
                .background(palette.cardBackground)
                .blur(radius: loadState.isInMemoryImageBlurred ? 24 : 0, opaque: true)
                .overlay {
                    if loadState.isInMemoryImageBlurred {
                        ZStack {
                            Color.black.opacity(colorScheme == .dark ? 0.45 : 0.24)
                            VStack(spacing: 6) {
                                Image(systemName: "eye.slash.fill")
                                    .font(.bitchatSystem(size: 20, weight: .semibold))
                                Text(String(localized: "media.image.tap_to_reveal", comment: "Caption on a blurred incoming image inviting a tap to reveal it"))
                                    .bitchatFont(size: 12, weight: .medium)
                            }
                            .foregroundColor(.white.opacity(0.92))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.black.opacity(colorScheme == .dark ? 0.52 : 0.42))
                            )
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func genericPlaceholder(icon: String, label: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundColor(palette.accent)
            Text(verbatim: label)
                .bitchatFont(size: 13, weight: .medium)
                .foregroundColor(palette.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(palette.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @MainActor
    private func loadIfNeeded(force: Bool = false, isFromMe: Bool = false) async {
        let targetHash = descriptor.h
        let ramOnly = isRAMOnlyConversation
        if loadState.descriptorHash != targetHash {
            loadState.syncCachedState(
                for: descriptor,
                isRAMOnly: ramOnly,
                isFromMe: isFromMe
            )
            inMemoryImage = nil
        }
        if !force, (loadState.localURL != nil && !ramOnly) || loadState.inMemoryData != nil { return }
        if loadingDescriptorHash == targetHash { return }
        loadingDescriptorHash = targetHash
        loadState.loadError = nil
        defer {
            if loadingDescriptorHash == targetHash {
                loadingDescriptorHash = nil
            }
        }
        do {
            let (plaintext, cachedURL) = try await viewServices.blossomMediaService.downloadAndDecryptData(
                descriptor,
                allowDiskCache: !ramOnly,
                mayWriteDisk: { !isRAMOnlyConversation }
            )
            guard !Task.isCancelled, loadState.descriptorHash == targetHash else { return }
            if ramOnly || cachedURL == nil {
                loadState.localURL = nil
                loadState.inMemoryData = plaintext
                if descriptor.isImage {
                    loadState.isInMemoryImageBlurred = !isFromMe
                    let decoded = await Task.detached(priority: .userInitiated) {
                        BlossomMediaService.decodeInMemoryImage(from: plaintext)
                    }.value
                    guard !Task.isCancelled, loadState.descriptorHash == targetHash else { return }
                    inMemoryImage = decoded
                }
            } else {
                loadState.localURL = cachedURL
                #if os(macOS)
                if descriptor.isAudio {
                    loadState.inMemoryData = plaintext
                }
                #endif
            }
        } catch {
            guard !Task.isCancelled, loadState.descriptorHash == targetHash else { return }
            loadState.loadError = error.localizedDescription
        }
    }
}

@Observable
@MainActor
final class EphemeralDataAudioPlayer: NSObject, AVAudioPlayerDelegate, ExclusivePlayback {
    private(set) var isPlaying = false
    private(set) var duration: TimeInterval = 0
    private(set) var progress: Double = 0

    /// Internal lifecycle visibility for deterministic session-acquisition tests.
    var isPlaybackStartPending: Bool { playbackSession.isPending }

    @ObservationIgnored private nonisolated(unsafe) var player: AVAudioPlayer?
    @ObservationIgnored private nonisolated(unsafe) var timer: Timer?
    @ObservationIgnored private let playbackSession: VoiceNotePlaybackSession
    @ObservationIgnored private let exclusivity: VoiceNotePlaybackCoordinator
    @ObservationIgnored private var data: Data
    @ObservationIgnored private(set) var wipedByPanic = false

    init(
        data: Data,
        sessionCoordinator: AudioSessionCoordinator? = nil,
        exclusivity: VoiceNotePlaybackCoordinator? = nil
    ) {
        var owned = Data(count: data.count)
        owned.withUnsafeMutableBytes { raw in
            _ = data.copyBytes(to: raw)
        }
        self.data = owned
        self.playbackSession = VoiceNotePlaybackSession(coordinator: sessionCoordinator)
        self.exclusivity = exclusivity ?? .shared
        super.init()
        self.exclusivity.registerPrepared(self)
    }

    /// Parses container duration off the main thread when a RAM-only voice note
    /// row enters the viewport, avoiding synchronous CoreAudio decode stalls
    /// during SwiftUI `StateObject` initialization while scrolling.
    func loadDurationIfNeeded() async {
        guard !wipedByPanic, !data.isEmpty, duration <= 0, player == nil else { return }
        let payload = data
        let parsedDuration: TimeInterval = await Task.detached(priority: .utility) {
            guard let probe = try? AVAudioPlayer(data: payload), probe.duration.isFinite else {
                return 0
            }
            return max(0, probe.duration)
        }.value
        guard !Task.isCancelled, !wipedByPanic, duration <= 0, parsedDuration > 0 else { return }
        duration = parsedDuration
    }

    deinit {
        let timer = self.timer
        let player = self.player
        if timer != nil || player != nil {
            MainThreadDeinit.perform(with: (timer, player)) { pair in
                pair.0?.invalidate()
                pair.1?.stop()
            }
        }
    }

    var formattedLabel: String {
        guard duration.isFinite, duration > 0 else { return "--:--" }
        let current = player?.currentTime ?? 0
        let displaySeconds = isPlaying ? max(0, Int(ceil(duration - current))) : Int(duration.rounded())
        return String(format: "%02d:%02d", displaySeconds / 60, displaySeconds % 60)
    }

    func toggle() {
        isPlaying ? stop() : play()
    }

    func play() {
        guard !wipedByPanic, !data.isEmpty else {
            stop()
            return
        }
        guard !isPlaying else { return }
        if player == nil {
            do {
                player = try AVAudioPlayer(data: data)
            } catch {
                SecureLogger.error("Failed to decode ephemeral voice note: \(error)", category: .voice)
                stop()
                return
            }
        }
        guard let player else {
            stop()
            return
        }
        duration = player.duration.isFinite ? max(0, player.duration) : 0
        exclusivity.activate(self)
        self.player = nil
        isPlaying = true
        playbackSession.start(player, onInterrupted: { [weak self] in
            self?.stop()
        }) { [weak self] prepared in
            guard let self else { return }
            guard let prepared else {
                self.stop()
                return
            }
            self.player = prepared
            prepared.delegate = self
            guard prepared.play() else {
                SecureLogger.error("Ephemeral voice note player refused to start", category: .voice)
                self.stop()
                return
            }
            self.startTimer()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        player?.stop()
        player?.currentTime = 0
        progress = 0
        isPlaying = false
        playbackSession.release()
        exclusivity.deactivate(self)
    }

    func pauseForExclusivity() {
        stop()
    }

    func stopForPanic() {
        wipedByPanic = true
        timer?.invalidate()
        timer = nil
        player?.stop()
        player = nil
        data.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress, raw.count > 0 {
                _ = memset_s(base, raw.count, 0, raw.count)
            }
        }
        data = Data()
        duration = 0
        progress = 0
        isPlaying = false
        playbackSession.release()
        exclusivity.deactivate(self)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully _: Bool) {
        let finishedPlayerID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self,
                  let currentPlayer = self.player,
                  ObjectIdentifier(currentPlayer) == finishedPlayerID else { return }
            self.stop()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let failedPlayerID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self,
                  let currentPlayer = self.player,
                  ObjectIdentifier(currentPlayer) == failedPlayerID else { return }
            if let error {
                SecureLogger.error("Ephemeral voice note decode error: \(error)", category: .voice)
            }
            self.stop()
        }
    }

    private func startTimer() {
        if timer != nil { return }
        let nextTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let p = self.player else { return }
                self.progress = p.duration > 0 ? min(1, max(0, p.currentTime / p.duration)) : 0
            }
        }
        nextTimer.tolerance = 0.015
        timer = nextTimer
        RunLoop.main.add(nextTimer, forMode: .common)
    }
}

private struct EphemeralDataVoiceNoteView: View {
    let data: Data
    @Environment(\.colorScheme) private var colorScheme
    @ThemedPalette private var palette
    @State private var player: EphemeralDataAudioPlayer?

    private func ensurePlayer() -> EphemeralDataAudioPlayer {
        if let player { return player }
        let created = EphemeralDataAudioPlayer(data: data)
        player = created
        return created
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: { ensurePlayer().toggle() }) {
                Image(systemName: (player?.isPlaying ?? false) ? "pause.fill" : "play.fill")
                    .foregroundColor(.white)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(palette.accent))
            }
            .buttonStyle(.plain)

            WaveformView(
                samples: Array(repeating: 0.25, count: 64),
                playbackProgress: player?.progress ?? 0,
                sendProgress: nil,
                onSeek: { _ in },
                isInteractive: false
            )

            Text(player?.formattedLabel ?? "--:--")
                .bitchatFont(size: 13)
                .foregroundColor(palette.secondary)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(palette.background.opacity(colorScheme == .dark ? 0.6 : 0.7))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(colorScheme == .dark ? palette.accent.opacity(0.3) : palette.accent.opacity(0.2), lineWidth: 1)
        )
        .task {
            await ensurePlayer().loadDurationIfNeeded()
        }
        .onDisappear {
            player?.stop()
        }
    }
}
