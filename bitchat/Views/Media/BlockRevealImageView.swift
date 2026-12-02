import SwiftUI

#if os(iOS)
import UIKit
private typealias PlatformImage = UIImage
#else
import AppKit
private typealias PlatformImage = NSImage
#endif

struct BlockRevealImageView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ThemedPalette private var palette
    private let url: URL
    private let revealProgress: Double?
    private let isSending: Bool
    private let onCancel: (() -> Void)?
    private let initiallyBlurred: Bool
    private let onOpen: (() -> Void)?
    private let onDelete: (() -> Void)?

    @State private var platformImage: PlatformImage?
    @State private var aspectRatio: CGFloat = 1
    @State private var isBlurred: Bool
    @State private var showDeleteConfirmation = false
    @State private var loadFailed = false
    @State private var loadGeneration: Int = 0
    @State private var loadedMaxPixelSize: Int = 0

    private enum Strings {
        static let tapToReveal = String(localized: "media.image.tap_to_reveal", comment: "Caption on a blurred incoming image inviting a tap to reveal it")
        static let open = String(localized: "media.image.action.open", comment: "Context menu action that opens an image full screen")
        static let reveal = String(localized: "media.image.action.reveal", comment: "Context menu action that reveals a blurred image")
        static let hide = String(localized: "media.image.action.hide", comment: "Context menu action that re-blurs a revealed image")
        static let delete = String(localized: "media.image.action.delete", comment: "Context menu action that deletes a received image")
        static let deleteConfirmTitle = String(localized: "media.image.delete_confirm_title", comment: "Title of the confirmation dialog before deleting a received image")
        static let deleteConfirmMessage = String(localized: "media.image.delete_confirm_message", comment: "Body of the confirmation dialog before deleting a received image")
        static let hiddenImage = String(localized: "media.image.accessibility.hidden", comment: "Accessibility label for a blurred incoming image")
        static let revealedImage = String(localized: "media.image.accessibility.revealed", comment: "Accessibility label for a revealed image")
        static let revealHint = String(localized: "media.image.accessibility.hint.reveal", comment: "Accessibility hint for a blurred image; activating it reveals the image")
        static let openHint = String(localized: "media.image.accessibility.hint.open", comment: "Accessibility hint for a revealed image; activating it opens the image full screen")
        static let sendingImage = String(localized: "media.image.accessibility.sending", comment: "Accessibility label for an image that is still sending")
        static let unavailableImage = String(localized: "media.image.accessibility.unavailable", comment: "Accessibility label for an image whose file could not be loaded")
        static let cancelSend = String(localized: "media.accessibility.cancel_send", comment: "Accessibility label for the cancel button on an in-flight media send")
    }

    init(
        url: URL,
        revealProgress: Double?,
        isSending: Bool,
        onCancel: (() -> Void)?,
        initiallyBlurred: Bool = false,
        onOpen: (() -> Void)? = nil,
        onDelete: (() -> Void)? = nil
    ) {
        self.url = url
        self.revealProgress = revealProgress
        self.isSending = isSending
        self.onCancel = onCancel
        self.initiallyBlurred = initiallyBlurred
        self.onOpen = onOpen
        self.onDelete = onDelete
        self._isBlurred = State(initialValue: initiallyBlurred)
    }

    private var fraction: Double {
        guard let revealProgress = revealProgress else { return 1 }
        return max(0, min(1, revealProgress))
    }

    var body: some View {
        // The DM sheet wraps the conversation in a high-priority
        // swipe-to-close DragGesture (ContentSheetViews). An ancestor
        // high-priority gesture starves descendant TapGestures, but Button
        // actions still fire — the reveal/open tap must stay a Button or
        // received DM images become untappable.
        Button(action: handleTap) {
            imageContent
        }
        .buttonStyle(.plain)
        // The cancel control must sit outside the Button label: nested
        // buttons don't get reliable independent hit testing, and the outer
        // tap is a no-op while sending — the x could become untappable.
        .overlay(alignment: .topTrailing) {
            if let onCancel = onCancel, isSending {
                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.bitchatSystem(size: 12, weight: .bold))
                        .padding(8)
                        .background(Circle().fill(Color.black.opacity(0.7)))
                        .foregroundColor(.white)
                        .padding(8)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Strings.cancelSend)
            }
        }
        .simultaneousGesture(hideSwipe)
        .onAppear {
            let targetMaxPixelSize = isBlurred
                ? ImageDownsampler.blurredPreviewMaxPixelSize
                : ImageDownsampler.inlineMaxPixelSize
            if platformImage == nil || loadedMaxPixelSize < targetMaxPixelSize {
                loadImage(maxPixelSize: targetMaxPixelSize)
            }
        }
        .onChange(of: url) {
            isBlurred = initiallyBlurred
            loadedMaxPixelSize = 0
            loadImage(maxPixelSize: initiallyBlurred ? ImageDownsampler.blurredPreviewMaxPixelSize : ImageDownsampler.inlineMaxPixelSize)
        }
        .onChange(of: isBlurred) { _, blurred in
            if !blurred && loadedMaxPixelSize < ImageDownsampler.inlineMaxPixelSize {
                loadImage(maxPixelSize: ImageDownsampler.inlineMaxPixelSize)
            } else if blurred && loadedMaxPixelSize > ImageDownsampler.blurredPreviewMaxPixelSize {
                // Reclaim full inline bitmap when user hides the image again.
                loadImage(maxPixelSize: ImageDownsampler.blurredPreviewMaxPixelSize)
            }
        }
        .contextMenu {
            if isSending {
                cancelSendAction
            } else {
                imageActions
            }
        }
        .alert(
            Strings.deleteConfirmTitle,
            isPresented: $showDeleteConfirmation
        ) {
            Button(Strings.delete, role: .destructive) {
                onDelete?()
            }
            Button(String(localized: "common.cancel"), role: .cancel) {}
        } message: {
            Text(verbatim: Strings.deleteConfirmMessage)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityHint(accessibilityHintText)
        .accessibilityAddTraits(isSending || loadFailed ? [] : .isButton)
        .accessibilityActions {
            if isSending {
                // children: .ignore collapses the visible cancel button, so
                // expose it as an action while the send is in flight.
                cancelSendAction
            } else {
                imageActions
            }
        }
    }

    @ViewBuilder
    private var imageContent: some View {
        let cardShape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        if let image = platformImage {
            // Blur the opaque rectangular image *before* clipping to the card
            // shape: applying an unclipped default (`opaque: false`) blur
            // after `.clipShape` bleeds a glowing halo outside the rounded
            // frame and darkens the inner perimeter on dark backgrounds.
            let baseImage = Image(platformImage: image)
                .resizable()
                .aspectRatio(aspectRatio, contentMode: .fit)
                .background(palette.cardBackground)
                .blur(radius: isBlurred ? 24 : 0, opaque: true)
            Group {
                if fraction < 1 {
                    baseImage
                        .mask(
                            BlockRevealMask(
                                fraction: fraction,
                                columns: 24,
                                rows: 16
                            )
                            .animation(.easeOut(duration: 0.2), value: fraction)
                        )
                } else {
                    baseImage
                }
            }
            .overlay {
                if isBlurred {
                    ZStack {
                        Color.black.opacity(colorScheme == .dark ? 0.45 : 0.24)
                        VStack(spacing: 6) {
                            Image(systemName: "eye.slash.fill")
                                .font(.bitchatSystem(size: 20, weight: .semibold))
                            Text(verbatim: Strings.tapToReveal)
                                // Themed: monospaced under matrix,
                                // system under liquid glass.
                                .bitchatFont(size: 12, weight: .medium)
                        }
                        .foregroundColor(.white.opacity(0.92))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.black.opacity(colorScheme == .dark ? 0.52 : 0.42))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                                )
                        )
                    }
                    .transition(.opacity)
                }
            }
            .clipShape(cardShape)
            .overlay(
                cardShape
                    .strokeBorder(palette.cardBorder, lineWidth: 1)
            )
            .contentShape(cardShape)
        } else {
            cardShape
                .fill(palette.secondary.opacity(0.2))
                .frame(height: 200)
                .overlay {
                    if loadFailed {
                        Image(systemName: "photo")
                            .font(.bitchatSystem(size: 24, weight: .semibold))
                            .foregroundColor(palette.secondary)
                    } else {
                        ProgressView()
                            .progressViewStyle(.circular)
                    }
                }
        }
    }

    @ViewBuilder
    private var cancelSendAction: some View {
        if let onCancel {
            Button(Strings.cancelSend, action: onCancel)
        }
    }

    @ViewBuilder
    private var imageActions: some View {
        // Open/reveal/hide would act on a file that failed to load, so only
        // offer delete (when available) to let users clean up the attachment.
        if !loadFailed {
            if isBlurred {
                Button(Strings.reveal) {
                    withAnimation(.easeOut(duration: 0.2)) { isBlurred = false }
                }
            } else {
                Button(Strings.open) { onOpen?() }
                Button(Strings.hide) {
                    withAnimation(.easeInOut(duration: 0.2)) { isBlurred = true }
                }
            }
        }
        if onDelete != nil {
            Button(Strings.delete, role: .destructive) { showDeleteConfirmation = true }
        }
    }

    private var accessibilityLabelText: String {
        if isSending { return Strings.sendingImage }
        if loadFailed { return Strings.unavailableImage }
        return isBlurred ? Strings.hiddenImage : Strings.revealedImage
    }

    private var accessibilityHintText: String {
        if isSending || loadFailed { return "" }
        return isBlurred ? Strings.revealHint : Strings.openHint
    }

    private func loadImage(maxPixelSize: Int) {
        loadFailed = false
        loadGeneration &+= 1
        let generation = loadGeneration
        let imageURL = url
        if let cached = ImageDownsampler.cachedImage(for: imageURL, maxPixelSize: maxPixelSize) {
            self.platformImage = cached
            self.loadedMaxPixelSize = maxPixelSize
            self.aspectRatio = cached.size.height > 0 ? cached.size.width / cached.size.height : 1
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let image = ImageDownsampler.loadDownsampledImage(
                from: imageURL,
                maxPixelSize: maxPixelSize
            )
            DispatchQueue.main.async {
                guard self.loadGeneration == generation else { return }
                guard let image else {
                    self.loadFailed = true
                    return
                }
                self.platformImage = image
                self.loadedMaxPixelSize = maxPixelSize
                self.aspectRatio = image.size.height > 0 ? image.size.width / image.size.height : 1
            }
        }
    }

    // Double-tap used to permanently delete the image — the most ingrained
    // photo gesture on mobile, racing the reveal tap, with no confirmation
    // and no way to get the file back. Delete now lives in the context menu
    // behind a confirmation; taps only reveal and open.
    private func handleTap() {
        guard !isSending, !loadFailed else { return }
        if isBlurred {
            withAnimation(.easeOut(duration: 0.2)) {
                isBlurred = false
            }
        } else {
            onOpen?()
        }
    }

    private var hideSwipe: some Gesture {
        DragGesture(minimumDistance: 20, coordinateSpace: .local).onEnded { value in
            guard !isSending, !loadFailed else { return }
            let horizontal = value.translation.width
            let vertical = value.translation.height
            guard abs(horizontal) > abs(vertical), abs(horizontal) > 40 else { return }
            if !isBlurred {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isBlurred = true
                }
            }
        }
    }
}

private struct BlockRevealMask: Shape {
    var fraction: Double
    let columns: Int
    let rows: Int

    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard fraction > 0, columns > 0, rows > 0 else { return path }
        let totalBlocks = columns * rows
        let revealCount = max(0, min(totalBlocks, Int(ceil(fraction * Double(totalBlocks)))))
        guard revealCount > 0 else { return path }
        if revealCount >= totalBlocks {
            path.addRect(rect)
            return path
        }
        let blockWidth = rect.width / CGFloat(columns)
        let blockHeight = rect.height / CGFloat(rows)
        let fullRows = revealCount / columns
        let partialColumns = revealCount % columns
        if fullRows > 0 {
            path.addRect(CGRect(x: 0, y: 0, width: rect.width, height: CGFloat(fullRows) * blockHeight))
        }
        if partialColumns > 0 {
            path.addRect(CGRect(
                x: 0,
                y: CGFloat(fullRows) * blockHeight,
                width: CGFloat(partialColumns) * blockWidth,
                height: blockHeight
            ))
        }
        return path
    }
}
