//
// BlossomMediaAttachmentView.swift
// bitchat
//
// Renders a NIP-92 Blossom media attachment inside feed cards with SHA-256
// verification and Stealth/Tor tap-to-load gating so scrolling never initiates
// passive external HTTP requests.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

struct BlossomMediaAttachmentView: View {
    let attachment: NostrProtocol.MediaAttachment
    /// Always tap-to-load by default so untrusted remote `imeta` URLs in public
    /// feeds can never harvest viewer IPs or read timestamps passively while
    /// scrolling (whether Tor is on or opted out in Everyday Mode).
    let requiresTapToLoad: Bool

    @Environment(\.appViewServices) private var viewServices
    @ThemedPalette private var palette
    @State private var loadedImage: ImageDownsampler.PlatformImage?
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var loadTask: Task<Void, Never>?
    @State private var isTorEnabled = NetworkActivationService.persistedTorPreference()

    init(
        attachment: NostrProtocol.MediaAttachment,
        requiresTapToLoad: Bool = true
    ) {
        self.attachment = attachment
        self.requiresTapToLoad = requiresTapToLoad
    }

    var body: some View {
        Group {
            if let image = loadedImage {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: .infinity)
                    .frame(maxHeight: 240)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(palette.cardBorder, lineWidth: 1)
                    )
            } else {
                Button(action: startLoad) {
                    HStack(spacing: 10) {
                        if isLoading {
                            ProgressView()
                                .frame(width: 22, height: 22)
                        } else {
                            Image(systemName: loadError != nil ? "exclamationmark.triangle" : "photo.badge.checkmark")
                                .font(.bitchatSystem(size: 16, weight: .semibold))
                                .foregroundColor(loadError != nil ? palette.alertRed : palette.locationAccent)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(statusTitle)
                                .bitchatFont(size: 12, weight: .semibold)
                                .foregroundColor(palette.primary)
                                .lineLimit(2)

                            Text(verbatim: "\(attachment.url.host ?? "blossom") · sha256:\(attachment.sha256Hex.prefix(8))…")
                                .bitchatFont(size: 10)
                                .foregroundColor(palette.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.secondary.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(palette.cardBorder, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isLoading)
            }
        }
        .onAppear {
            isTorEnabled = NetworkActivationService.persistedTorPreference()
            if let cached = viewServices.blossomMediaService.cachedImage(for: attachment.sha256Hex) {
                loadedImage = cached
            } else if !requiresTapToLoad {
                startLoad()
            }
        }
        .onChange(of: attachment.id) { _, _ in
            loadTask?.cancel()
            loadTask = nil
            isLoading = false
            loadError = nil
            loadedImage = viewServices.blossomMediaService.cachedImage(for: attachment.sha256Hex)
        }
        .onReceive(NotificationCenter.default.publisher(for: .TorUserPreferenceChanged)) { _ in
            isTorEnabled = NetworkActivationService.persistedTorPreference()
        }
        .onReceive(NotificationCenter.default.publisher(for: PrivacyModeSettings.didChangeNotification)) { _ in
            isTorEnabled = NetworkActivationService.persistedTorPreference()
        }
        .onDisappear {
            loadTask?.cancel()
            loadTask = nil
            isLoading = false
        }
    }

    private var statusTitle: String {
        if let loadError { return loadError }
        if isLoading {
            return String(localized: "place_feed.media.loading", defaultValue: "Loading verified image…", comment: "Status while downloading and SHA-256 verifying a remote Blossom image")
        }
        if isTorEnabled {
            return String(localized: "place_feed.media.tap_to_load_tor", defaultValue: "Tap to load image over Tor", comment: "Button prompting user to explicitly load a remote Blossom image over Tor")
        }
        return String(localized: "media.image.tap_to_reveal")
    }

    private func startLoad() {
        guard !isLoading, loadedImage == nil else { return }
        let targetID = attachment.id
        isLoading = true
        loadError = nil
        loadTask?.cancel()
        let blossomService = viewServices.blossomMediaService
        loadTask = Task {
            do {
                let image = try await blossomService.fetchVerifiedImage(for: attachment)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard self.attachment.id == targetID else { return }
                    self.loadedImage = image
                    self.isLoading = false
                    self.loadTask = nil
                }
            } catch is CancellationError {
                await MainActor.run {
                    self.isLoading = false
                    self.loadTask = nil
                }
            } catch {
                await MainActor.run {
                    guard self.attachment.id == targetID else { return }
                    self.loadError = error.localizedDescription
                    self.isLoading = false
                    self.loadTask = nil
                }
            }
        }
    }
}

extension Image {
    init(platformImage: ImageDownsampler.PlatformImage) {
        #if os(iOS)
        self.init(uiImage: platformImage)
        #else
        self.init(nsImage: platformImage)
        #endif
    }
}
