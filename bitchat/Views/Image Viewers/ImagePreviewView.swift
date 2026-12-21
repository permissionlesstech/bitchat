//
// ImagePreviewView.swift
// bitchat
//
// Fullscreen media lightbox with scoped presentation host, pinch/double-tap
// zoom, bounded pan, interactive swipe-down dismiss, native share/save, and
// floating Liquid Glass controls.
// This is free and unencumbered software released into the public domain.
//

import BitLogger
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Identifiable payload passed to item-based modal presenters so opening an
/// image never races with SwiftUI's boolean `.sheet`/`.fullScreenCover` state.
struct PresentedImagePreview: Identifiable, Equatable {
    let id: UUID
    let url: URL

    init(id: UUID = UUID(), url: URL) {
        self.id = id
        self.url = url
    }
}

/// Environment action resolved by the nearest ancestor `.imagePreviewHost(...)`
/// modal boundary (root view, DM/people sheet, or contact detail sheet), so
/// opening an image always presents directly on top of the active surface
/// instead of deadlocking behind an open parent sheet.
struct OpenImagePreviewAction: Sendable {
    private let handler: @MainActor @Sendable (URL) -> Void

    init(_ handler: @escaping @MainActor @Sendable (URL) -> Void = { _ in }) {
        self.handler = handler
    }

    @MainActor
    func callAsFunction(_ url: URL) {
        handler(url)
    }
}

private struct OpenImagePreviewActionKey: EnvironmentKey {
    static let defaultValue = OpenImagePreviewAction()
}

extension EnvironmentValues {
    var openImagePreview: OpenImagePreviewAction {
        get { self[OpenImagePreviewActionKey.self] }
        set { self[OpenImagePreviewActionKey.self] = newValue }
    }
}

private struct ImagePreviewHostModifier: ViewModifier {
    @Environment(AppChromeModel.self) private var appChromeModel: AppChromeModel?
    var isPresented: Binding<Bool>?
    @State private var presentedImage: PresentedImagePreview?

    func body(content: Content) -> some View {
        content
            .environment(\.openImagePreview, OpenImagePreviewAction { url in
                #if os(iOS)
                UIApplication.shared.sendAction(
                    #selector(UIResponder.resignFirstResponder),
                    to: nil,
                    from: nil,
                    for: nil
                )
                #endif
                presentedImage = PresentedImagePreview(url: url)
                isPresented?.wrappedValue = true
            })
            .onChange(of: presentedImage != nil) { _, newValue in
                isPresented?.wrappedValue = newValue
            }
            .onChange(of: isPresented?.wrappedValue ?? false) { _, newValue in
                if !newValue && presentedImage != nil {
                    presentedImage = nil
                }
            }
            .onChange(of: appChromeModel?.panicResetToken) { _, _ in
                if presentedImage != nil {
                    presentedImage = nil
                }
                if isPresented?.wrappedValue == true {
                    isPresented?.wrappedValue = false
                }
            }
            .background {
                // Attach the modal presentation on a dedicated background node
                // so it never collides with sibling `.fullScreenCover` or
                // `.sheet` modifiers (e.g. `mediaPickerPresentation`) on the
                // host view.
                #if os(iOS)
                Color.clear
                    .fullScreenCover(
                        item: $presentedImage,
                        onDismiss: {
                            if presentedImage == nil {
                                isPresented?.wrappedValue = false
                            }
                        }
                    ) { item in
                        ImagePreviewView(url: item.url)
                            .presentationBackground(.clear)
                    }
                #else
                Color.clear
                    .sheet(
                        item: $presentedImage,
                        onDismiss: {
                            if presentedImage == nil {
                                isPresented?.wrappedValue = false
                            }
                        }
                    ) { item in
                        ImagePreviewView(url: item.url)
                    }
                #endif
            }
    }
}

extension View {
    /// Installs a local fullscreen image lightbox host at this modal boundary.
    /// Descendants trigger it via `@Environment(\.openImagePreview)`.
    func imagePreviewHost(isPresented: Binding<Bool>? = nil) -> some View {
        modifier(ImagePreviewHostModifier(isPresented: isPresented))
    }
}

/// Pure geometry and gesture decision rules for `ImagePreviewView` so zoom,
/// pan clamping, and interactive drag-to-dismiss are deterministic and testable.
enum ImagePreviewZoomPolicy {
    static let minScale: CGFloat = 1.0
    static let rubberBandMinScale: CGFloat = 0.85
    static let maxScale: CGFloat = 5.0
    static let doubleTapScale: CGFloat = 2.5
    static let zoomedThreshold: CGFloat = 1.01
    static let dismissDragDistanceThreshold: CGFloat = 110
    static let dismissPredictedDistanceThreshold: CGFloat = 160

    static func fittedImageSize(imageSize: CGSize, in containerSize: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0,
              containerSize.width > 0, containerSize.height > 0,
              imageSize.width.isFinite, imageSize.height.isFinite,
              containerSize.width.isFinite, containerSize.height.isFinite else {
            return .zero
        }
        let scale = min(containerSize.width / imageSize.width, containerSize.height / imageSize.height)
        return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }

    static func clampedOffset(
        _ offset: CGSize,
        scale: CGFloat,
        imageSize: CGSize,
        containerSize: CGSize
    ) -> CGSize {
        let effectiveScale = max(minScale, scale)
        guard effectiveScale > zoomedThreshold else { return .zero }
        let fitted = fittedImageSize(imageSize: imageSize, in: containerSize)
        guard fitted.width > 0, fitted.height > 0 else { return .zero }

        let maxX = max(0, (fitted.width * effectiveScale - containerSize.width) / 2)
        let maxY = max(0, (fitted.height * effectiveScale - containerSize.height) / 2)
        return CGSize(
            width: min(max(offset.width, -maxX), maxX),
            height: min(max(offset.height, -maxY), maxY)
        )
    }

    /// Computes the clamped pan offset that keeps the double-tapped point
    /// anchored under the tap location when zooming from 1x to `targetScale`.
    static func doubleTapZoomOffset(
        tapLocation: CGPoint,
        containerSize: CGSize,
        targetScale: CGFloat,
        imageSize: CGSize
    ) -> CGSize {
        guard containerSize.width > 0, containerSize.height > 0, targetScale > minScale else {
            return .zero
        }
        let dx = tapLocation.x - (containerSize.width / 2)
        let dy = tapLocation.y - (containerSize.height / 2)
        let raw = CGSize(
            width: -dx * (targetScale - 1),
            height: -dy * (targetScale - 1)
        )
        return clampedOffset(raw, scale: targetScale, imageSize: imageSize, containerSize: containerSize)
    }

    static func shouldDismiss(
        translation: CGSize,
        predictedEndTranslation: CGSize
    ) -> Bool {
        guard translation.height > 0 else { return false }
        guard abs(translation.height) >= abs(translation.width) * 0.8 else { return false }
        return translation.height >= dismissDragDistanceThreshold
            || predictedEndTranslation.height >= dismissPredictedDistanceThreshold
    }

    static func dismissBackdropOpacity(for dragHeight: CGFloat) -> Double {
        guard dragHeight > 0 else { return 1.0 }
        let progress = min(1.0, Double(dragHeight) / 300.0)
        return 1.0 - (progress * 0.75)
    }

    static func dismissScale(for dragHeight: CGFloat) -> CGFloat {
        guard dragHeight > 0 else { return 1.0 }
        let progress = min(1.0, dragHeight / 300.0)
        return 1.0 - (progress * 0.14)
    }

    static func isActiveDismissDrag(translation: CGSize) -> Bool {
        translation.height > 0 && translation.height.isFinite && translation.width.isFinite
    }

    static func activeDismissOffset(for translation: CGSize) -> CGSize {
        guard isActiveDismissDrag(translation: translation) else { return .zero }
        return CGSize(
            width: translation.width * 0.35,
            height: translation.height
        )
    }

    static func isSameFile(_ destination: URL, as source: URL) -> Bool {
        let canonicalDestination = destination.resolvingSymlinksInPath().standardizedFileURL
        let canonicalSource = source.resolvingSymlinksInPath().standardizedFileURL
        if canonicalDestination == canonicalSource {
            return true
        }
        if let destID = try? destination.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
           let srcID = try? source.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier {
            return destID.isEqual(srcID)
        }
        return false
    }
}

/// Validates that a preview URL points to an existing, readable regular file
/// before presenting `UIDocumentPickerViewController(forExporting:asCopy:)` or
/// `NSSavePanel`, preventing `NSInternalInconsistencyException` crashes when a
/// cached bitmap outlives its purged file on disk.
enum ImagePreviewExportPolicy {
    static func isExportableFile(
        at url: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        guard url.isFileURL else { return false }
        let path = url.path(percentEncoded: false)
        guard !path.isEmpty else { return false }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return false
        }
        return fileManager.isReadableFile(atPath: path)
    }
}

#if os(macOS)
/// Shares a sealed private Blossom cache entry as decrypted image bytes. On
/// macOS its file URL points at ciphertext, which no other app can open.
struct SealedCacheImageShareItem: Transferable {
    let url: URL
    let contentType: UTType

    /// Returns `nil` for ordinary files, which are shared by URL.
    init?(url: URL) {
        guard BlossomMediaService.isSealedCacheFile(at: url) else { return nil }
        self.url = url
        let fileType = UTType(filenameExtension: url.pathExtension)
        self.contentType = [.png, .webP].first { $0 == fileType } ?? .jpeg
    }

    static var transferRepresentation: some TransferRepresentation {
        representation(for: .jpeg)
        representation(for: .png)
        representation(for: .webP)
    }

    private static func representation(for type: UTType) -> some TransferRepresentation<SealedCacheImageShareItem> {
        DataRepresentation(exportedContentType: type) { try $0.decryptedData() }
            .exportingCondition { $0.contentType == type }
            .suggestedFileName { $0.url.lastPathComponent }
    }

    private func decryptedData() throws -> Data {
        guard case .decrypted(let data) = BlossomMediaService.encryptedCachePayload(at: url) else {
            SecureLogger.warning("Skipping image share because encrypted cache entry could not be decrypted", category: .media)
            throw CocoaError(.fileReadCorruptFile)
        }
        return data
    }
}
#endif

struct ImagePreviewView: View {
    let url: URL

    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @State private var showExporter = false
    @State private var platformImage: UIImage?
    #else
    @State private var platformImage: NSImage?
    @State private var sealedShareItem: SealedCacheImageShareItem?
    #endif
    @State private var isExportableFile: Bool
    @State private var loadFailed = false
    @State private var loadGeneration: Int = 0
    @State private var isChromeVisible = true
    @State private var lastZoomScale: CGFloat = ImagePreviewZoomPolicy.minScale
    @State private var lastPanOffset: CGSize = .zero
    // Gesture-driven transient state uses `@GestureState` so system gesture
    // cancellation (Control Center, Notification Center, incoming call) always
    // resets cleanly instead of trapping the overlay hidden or stuck mid-drag.
    @GestureState private var activeMagnification: CGFloat = 1.0
    @GestureState private var isPinchActive = false
    @GestureState private var activePanDelta: CGSize = .zero
    @GestureState private var activeDismissTranslation: CGSize = .zero
    @GestureState private var isDismissDragActive = false

    init(url: URL) {
        self.url = url
        // Seed immediately with the cached full-screen or inline bitmap so the
        // lightbox opens without a blank spinner flash while full-res decodes.
        let seeded = ImageDownsampler.cachedImage(
            for: url,
            maxPixelSize: ImageDownsampler.fullScreenMaxPixelSize
        ) ?? ImageDownsampler.cachedImage(
            for: url,
            maxPixelSize: ImageDownsampler.inlineMaxPixelSize
        )
        _platformImage = State(initialValue: seeded)
        _isExportableFile = State(initialValue: ImagePreviewExportPolicy.isExportableFile(at: url))
        #if os(macOS)
        _sealedShareItem = State(initialValue: SealedCacheImageShareItem(url: url))
        #endif
    }

    private var effectiveZoomScale: CGFloat {
        guard isPinchActive else { return lastZoomScale }
        let raw = lastZoomScale * activeMagnification
        return min(
            max(raw, ImagePreviewZoomPolicy.rubberBandMinScale),
            ImagePreviewZoomPolicy.maxScale
        )
    }

    private var isZoomed: Bool {
        effectiveZoomScale > ImagePreviewZoomPolicy.zoomedThreshold
    }

    private var effectiveDismissOffset: CGSize {
        guard isDismissDragActive, !isPinchActive else { return .zero }
        return ImagePreviewZoomPolicy.activeDismissOffset(for: activeDismissTranslation)
    }

    private var backdropOpacity: Double {
        ImagePreviewZoomPolicy.dismissBackdropOpacity(for: effectiveDismissOffset.height)
    }

    private var activeImageSize: CGSize {
        platformImage?.size ?? .zero
    }

    private func effectivePanOffset(in containerSize: CGSize) -> CGSize {
        guard isZoomed || isPinchActive else { return .zero }
        let proposed = CGSize(
            width: lastPanOffset.width + activePanDelta.width,
            height: lastPanOffset.height + activePanDelta.height
        )
        return ImagePreviewZoomPolicy.clampedOffset(
            proposed,
            scale: effectiveZoomScale,
            imageSize: activeImageSize,
            containerSize: containerSize
        )
    }

    var body: some View {
        GeometryReader { proxy in
            let containerSize = proxy.size
            let dismissOffset = effectiveDismissOffset
            let panOffset = effectivePanOffset(in: containerSize)
            let dragScale = ImagePreviewZoomPolicy.dismissScale(for: dismissOffset.height)
            let hidingChromeForDrag = isDismissDragActive && !isPinchActive

            ZStack {
                Color.black
                    .opacity(backdropOpacity)
                    .ignoresSafeArea()

                Group {
                    if let image = platformImage {
                        Image(platformImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: containerSize.width, maxHeight: containerSize.height)
                            .accessibilityLabel(String(localized: "media.image.accessibility.preview", defaultValue: "Full-screen photo", comment: "Accessibility label for the full-screen image preview"))
                            .accessibilityAddTraits(.isImage)
                    } else if loadFailed {
                        VStack(spacing: 10) {
                            Image(systemName: "photo")
                                .font(.bitchatSystem(size: 32, weight: .semibold))
                                .foregroundColor(.white.opacity(0.7))
                            Text(
                                String(
                                    localized: "media.image.accessibility.unavailable",
                                    defaultValue: "Image unavailable",
                                    comment: "Fallback label when a full-screen image file could not be loaded"
                                )
                            )
                            .bitchatFont(size: 14, weight: .medium)
                            .foregroundColor(.white.opacity(0.75))
                        }
                    } else {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .tint(.white)
                    }
                }
                .scaleEffect(effectiveZoomScale * dragScale)
                .offset(
                    x: panOffset.width + dismissOffset.width,
                    y: panOffset.height + dismissOffset.height
                )
                .frame(width: containerSize.width, height: containerSize.height)
                .contentShape(Rectangle())
                .gesture(
                    SpatialTapGesture(count: 2)
                        .onEnded { value in
                            handleDoubleTap(at: value.location, in: containerSize)
                        }
                        .exclusively(
                            before: TapGesture(count: 1).onEnded {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    isChromeVisible.toggle()
                                }
                            }
                        )
                )
                .simultaneousGesture(
                    MagnifyGesture()
                        .updating($isPinchActive) { _, state, _ in
                            guard platformImage != nil, !isDismissDragActive else { return }
                            state = true
                        }
                        .updating($activeMagnification) { value, state, _ in
                            guard platformImage != nil, !isDismissDragActive else { return }
                            state = value.magnification
                        }
                        .onEnded { value in
                            guard platformImage != nil, !isDismissDragActive else { return }
                            let raw = lastZoomScale * value.magnification
                            let nextScale = min(
                                max(raw, ImagePreviewZoomPolicy.rubberBandMinScale),
                                ImagePreviewZoomPolicy.maxScale
                            )
                            if nextScale <= ImagePreviewZoomPolicy.zoomedThreshold {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                    resetZoom()
                                }
                            } else {
                                let clamped = ImagePreviewZoomPolicy.clampedOffset(
                                    lastPanOffset,
                                    scale: nextScale,
                                    imageSize: activeImageSize,
                                    containerSize: containerSize
                                )
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.88)) {
                                    lastZoomScale = nextScale
                                    lastPanOffset = clamped
                                }
                            }
                        }
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 8)
                        .updating($activePanDelta) { value, state, _ in
                            guard lastZoomScale > ImagePreviewZoomPolicy.zoomedThreshold || isPinchActive else { return }
                            state = value.translation
                        }
                        .updating($isDismissDragActive) { value, state, _ in
                            #if os(iOS)
                            guard !isPinchActive, lastZoomScale <= ImagePreviewZoomPolicy.zoomedThreshold else { return }
                            state = ImagePreviewZoomPolicy.isActiveDismissDrag(translation: value.translation)
                            #endif
                        }
                        .updating($activeDismissTranslation) { value, state, _ in
                            #if os(iOS)
                            guard !isPinchActive, lastZoomScale <= ImagePreviewZoomPolicy.zoomedThreshold else { return }
                            if ImagePreviewZoomPolicy.isActiveDismissDrag(translation: value.translation) {
                                state = value.translation
                            }
                            #endif
                        }
                        .onEnded { value in
                            guard !isPinchActive else { return }
                            if lastZoomScale > ImagePreviewZoomPolicy.zoomedThreshold {
                                let proposed = CGSize(
                                    width: lastPanOffset.width + value.translation.width,
                                    height: lastPanOffset.height + value.translation.height
                                )
                                lastPanOffset = ImagePreviewZoomPolicy.clampedOffset(
                                    proposed,
                                    scale: lastZoomScale,
                                    imageSize: activeImageSize,
                                    containerSize: containerSize
                                )
                            } else {
                                #if os(iOS)
                                if ImagePreviewZoomPolicy.shouldDismiss(
                                    translation: value.translation,
                                    predictedEndTranslation: value.predictedEndTranslation
                                ) {
                                    dismiss()
                                }
                                #endif
                            }
                        }
                )

                chromeOverlay(containerSize: containerSize)
                    .opacity(isChromeVisible && !hidingChromeForDrag ? 1 : 0)
                    .allowsHitTesting(isChromeVisible && !hidingChromeForDrag)
            }
            .onChange(of: containerSize) { _, newSize in
                guard lastZoomScale > ImagePreviewZoomPolicy.zoomedThreshold else { return }
                lastPanOffset = ImagePreviewZoomPolicy.clampedOffset(
                    lastPanOffset,
                    scale: lastZoomScale,
                    imageSize: activeImageSize,
                    containerSize: newSize
                )
            }
        }
        .preferredColorScheme(.dark)
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 760, minHeight: 420, idealHeight: 580)
        #endif
        .onAppear(perform: loadImage)
        .onChange(of: url) { _, _ in
            loadImage()
        }
        #if os(iOS)
        .sheet(isPresented: $showExporter) {
            FileExportWrapper(url: url) {
                isExportableFile = false
                showExporter = false
            }
        }
        #endif
    }

    @ViewBuilder
    private var shareLink: some View {
        #if os(macOS)
        if let sealedShareItem {
            ShareLink(item: sealedShareItem, preview: SharePreview(url.lastPathComponent)) { shareLabel }
        } else {
            ShareLink(item: url) { shareLabel }
        }
        #else
        ShareLink(item: url) { shareLabel }
        #endif
    }

    private var shareLabel: some View {
        Label(
            String(localized: "common.share", defaultValue: "Share", comment: "Button to share media"),
            systemImage: "square.and.arrow.up"
        )
        .font(.bitchatSystem(size: 14, weight: .semibold))
        .foregroundColor(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private func chromeOverlay(containerSize: CGSize) -> some View {
        VStack {
            HStack {
                if isZoomed {
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                            resetZoom()
                        }
                    } label: {
                        Text(verbatim: "\(Int((effectiveZoomScale * 100).rounded()))%")
                            .bitchatFont(size: 12, weight: .semibold)
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(
                                Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.75)
                            )
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut("0", modifiers: .command)
                    .accessibilityLabel(String(localized: "media.image.accessibility.reset_zoom", defaultValue: "Reset zoom", comment: "Accessibility label to reset full-screen photo zoom to 1x"))
                }

                Spacer()

                Button(action: { dismiss() }) {
                    Image(systemName: "xmark")
                        .font(.bitchatSystem(size: 14, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 36, height: 36)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(
                            Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.75)
                        )
                        .contentShape(Circle().inset(by: -4))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel(String(localized: "close", defaultValue: "Close", comment: "Button to dismiss fullscreen media viewer"))
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)

            Spacer()

            HStack(spacing: 12) {
                #if os(macOS)
                let canZoomOut = effectiveZoomScale > ImagePreviewZoomPolicy.minScale
                let canZoomIn = effectiveZoomScale < ImagePreviewZoomPolicy.maxScale
                HStack(spacing: 4) {
                    Button {
                        stepZoom(by: -0.5, containerSize: containerSize)
                    } label: {
                        Image(systemName: "minus.magnifyingglass")
                            .font(.bitchatSystem(size: 14, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canZoomOut)
                    .opacity(canZoomOut ? 1 : 0.45)
                    .keyboardShortcut("-", modifiers: .command)
                    .accessibilityLabel(String(localized: "media.image.accessibility.zoom_out", defaultValue: "Zoom out", comment: "Accessibility label to zoom out of full-screen photo"))

                    Button {
                        stepZoom(by: 0.5, containerSize: containerSize)
                    } label: {
                        Image(systemName: "plus.magnifyingglass")
                            .font(.bitchatSystem(size: 14, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canZoomIn)
                    .opacity(canZoomIn ? 1 : 0.45)
                    .keyboardShortcut("=", modifiers: .command)
                    .accessibilityLabel(String(localized: "media.image.accessibility.zoom_in", defaultValue: "Zoom in", comment: "Accessibility label to zoom in on full-screen photo"))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.75)
                )
                #endif

                let canExport = platformImage != nil && !loadFailed && isExportableFile

                shareLink
                    .buttonStyle(.plain)
                    .disabled(!canExport)
                    .opacity(canExport ? 1 : 0.45)

                Button(action: saveCopy) {
                    Label(
                        String(localized: "save", defaultValue: "Save", comment: "Button to save media to device"),
                        systemImage: "square.and.arrow.down"
                    )
                    .font(.bitchatSystem(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(
                        Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.75)
                    )
                }
                .buttonStyle(.plain)
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!canExport)
                .opacity(canExport ? 1 : 0.45)
            }
            .padding(.bottom, 28)
        }
    }

    private func handleDoubleTap(at location: CGPoint, in containerSize: CGSize) {
        guard platformImage != nil else { return }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
            if isZoomed {
                resetZoom()
            } else {
                let targetScale = ImagePreviewZoomPolicy.doubleTapScale
                let targetOffset = ImagePreviewZoomPolicy.doubleTapZoomOffset(
                    tapLocation: location,
                    containerSize: containerSize,
                    targetScale: targetScale,
                    imageSize: activeImageSize
                )
                lastZoomScale = targetScale
                lastPanOffset = targetOffset
            }
        }
    }

    #if os(macOS)
    private func stepZoom(by delta: CGFloat, containerSize: CGSize) {
        guard platformImage != nil else { return }
        let targetScale = min(
            max(effectiveZoomScale + delta, ImagePreviewZoomPolicy.minScale),
            ImagePreviewZoomPolicy.maxScale
        )
        withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
            if targetScale <= ImagePreviewZoomPolicy.zoomedThreshold {
                resetZoom()
            } else {
                lastZoomScale = targetScale
                lastPanOffset = ImagePreviewZoomPolicy.clampedOffset(
                    lastPanOffset,
                    scale: targetScale,
                    imageSize: activeImageSize,
                    containerSize: containerSize
                )
            }
        }
    }
    #endif

    private func resetZoom() {
        lastZoomScale = ImagePreviewZoomPolicy.minScale
        lastPanOffset = .zero
    }

    static func resolvedReloadState(
        decodedFullScreenImage: ImageDownsampler.PlatformImage?
    ) -> (image: ImageDownsampler.PlatformImage?, loadFailed: Bool) {
        if let decodedFullScreenImage {
            return (decodedFullScreenImage, false)
        }
        return (nil, true)
    }

    private func loadImage() {
        loadGeneration &+= 1
        let expectedGeneration = loadGeneration
        let imageURL = url
        isExportableFile = ImagePreviewExportPolicy.isExportableFile(at: imageURL)
        #if os(macOS)
        sealedShareItem = SealedCacheImageShareItem(url: imageURL)
        #endif
        if let cached = ImageDownsampler.cachedImage(
            for: imageURL,
            maxPixelSizes: [
                ImageDownsampler.fullScreenMaxPixelSize,
                ImageDownsampler.inlineMaxPixelSize,
                ImageDownsampler.contactThumbnailMaxPixelSize
            ]
        ) {
            self.platformImage = cached.image
            self.loadFailed = false
            if cached.maxPixelSize >= ImageDownsampler.fullScreenMaxPixelSize {
                return
            }
        } else {
            self.platformImage = nil
            self.loadFailed = false
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let image = ImageDownsampler.loadDownsampledImage(
                from: imageURL,
                maxPixelSize: ImageDownsampler.fullScreenMaxPixelSize
            )
            let fileExportable = ImagePreviewExportPolicy.isExportableFile(at: imageURL)
            DispatchQueue.main.async {
                guard self.loadGeneration == expectedGeneration else { return }
                self.isExportableFile = fileExportable
                let resolved = Self.resolvedReloadState(decodedFullScreenImage: image)
                self.platformImage = resolved.image
                self.loadFailed = resolved.loadFailed
            }
        }
    }

    private func saveCopy() {
        guard ImagePreviewExportPolicy.isExportableFile(at: url) else {
            isExportableFile = false
            SecureLogger.warning("Skipping image export because backing file is unavailable", category: .media)
            return
        }
        #if os(iOS)
        showExporter = true
        #else
        Task { @MainActor in
            let panel = NSSavePanel()
            panel.canCreateDirectories = true
            panel.nameFieldStringValue = url.lastPathComponent
            panel.prompt = String(localized: "save", defaultValue: "Save", comment: "Save button label")
            if panel.runModal() == .OK, let destination = panel.url {
                guard ImagePreviewExportPolicy.isExportableFile(at: url) else {
                    isExportableFile = false
                    SecureLogger.warning("Skipping image export because backing file disappeared before copy", category: .media)
                    return
                }
                guard !ImagePreviewZoomPolicy.isSameFile(destination, as: url) else {
                    return
                }
                do {
                    if FileManager.default.fileExists(atPath: destination.path) {
                        try FileManager.default.removeItem(at: destination)
                    }
                    switch BlossomMediaService.encryptedCachePayload(at: url) {
                    case .decrypted(let decryptedData):
                        try decryptedData.write(to: destination, options: .atomic)
                    case .unreadable:
                        isExportableFile = false
                        SecureLogger.warning("Skipping image export because encrypted cache entry could not be decrypted", category: .media)
                    case .notEncryptedCache:
                        try FileManager.default.copyItem(at: url, to: destination)
                    }
                } catch {
                    SecureLogger.error("Failed to save image preview copy: \(error)", category: .media)
                }
            }
        }
        #endif
    }

    #if os(iOS)
    @MainActor
    static func makeExporterViewController(
        for url: URL,
        fileManager: FileManager = .default,
        onUnavailable: @escaping @MainActor @Sendable () -> Void
    ) -> UIViewController {
        guard ImagePreviewExportPolicy.isExportableFile(at: url, fileManager: fileManager) else {
            SecureLogger.warning("Aborted document export sheet because backing image file is missing", category: .media)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    onUnavailable()
                }
            }
            return UIViewController()
        }
        let controller = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        controller.shouldShowFileExtensions = true
        return controller
    }

    private struct FileExportWrapper: UIViewControllerRepresentable {
        let url: URL
        let onUnavailable: @MainActor @Sendable () -> Void

        func makeUIViewController(context: Context) -> UIViewController {
            ImagePreviewView.makeExporterViewController(
                for: url,
                onUnavailable: onUnavailable
            )
        }

        func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
    }
    #endif
}

#Preview {
    let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("dummy.jpg")
    if !FileManager.default.fileExists(atPath: tempURL.path(percentEncoded: false)) {
        #if os(iOS)
        let image = UIImage(named: "dummy")
        let data = image?.jpegData(compressionQuality: 0.8)
        let _ = try? data?.write(to: tempURL)
        #elseif os(macOS)
        let image = NSImage(named: "dummy")
        var rect = NSRect(origin: .zero, size: image?.size ?? .zero)
        if let cgImage = image?.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
            let rep = NSBitmapImageRep(cgImage: cgImage)
            let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
            let _ = try? jpegData?.write(to: tempURL)
        }
        #endif
    }
    ImagePreviewView(url: tempURL)
}
