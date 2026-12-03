//
// ContentSplitLayout.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

/// Side-by-side two-column layout for wide displays (iPhone Duo inner display
/// in book orientation), split along the physical hinge so neither pane
/// straddles the fold. `nil` keeps the single-column layout.
struct ContentSplitLayout: Equatable {
    /// Narrower than this, timelines and people/chat views become cramped.
    static let minimumColumnWidth: CGFloat = 340
    /// Hinge margin gap (20pt per side) used before the system reports a
    /// `ReservedRegion(.division)` or on toolchains prior to iOS 27.1, so
    /// columns do not shift when the first region arrives.
    static let fallbackGapWidth: CGFloat = 40
    /// Desktop two-column gap on wide macOS windows (no physical hinge).
    static let desktopGapWidth: CGFloat = 12
    /// Upper bound on the desktop leading column so ultra-wide windows give
    /// extra horizontal space to the active conversation or feed canvas.
    static let maximumDesktopLeadingWidth: CGFloat = 440

    let leadingWidth: CGFloat
    let gapWidth: CGFloat
    let trailingWidth: CGFloat

    /// Resolves a native master-detail two-column layout for wide desktop
    /// (macOS) windows, collapsing to `nil` (single-column) when narrower than
    /// two `minimumColumnWidth` panes plus `desktopGapWidth`.
    static func resolveDesktop(
        width: CGFloat,
        height: CGFloat
    ) -> ContentSplitLayout? {
        guard width > 0, height > 0 else { return nil }
        let usableWidth = width - desktopGapWidth
        guard usableWidth >= minimumColumnWidth * 2 else { return nil }
        let preferredLeading = floor(width * 0.40)
        let leadingWidth = min(
            max(preferredLeading, minimumColumnWidth),
            min(maximumDesktopLeadingWidth, usableWidth - minimumColumnWidth)
        )
        let trailingWidth = usableWidth - leadingWidth
        guard leadingWidth >= minimumColumnWidth,
              trailingWidth >= minimumColumnWidth else {
            return nil
        }
        return ContentSplitLayout(
            leadingWidth: leadingWidth,
            gapWidth: desktopGapWidth,
            trailingWidth: trailingWidth
        )
    }

    /// Resolves the two-column layout in layout-direction coordinates (ready
    /// for a SwiftUI `HStack`).
    ///
    /// - Parameters:
    ///   - isRegularWidth: Whether `horizontalSizeClass == .regular`.
    ///   - width: Content width inside the safe area.
    ///   - height: Content height inside the safe area.
    ///   - leadingInset: Layout-leading safe-area inset.
    ///   - trailingInset: Layout-trailing safe-area inset.
    ///   - isRightToLeft: Whether `layoutDirection == .rightToLeft`.
    ///   - division: The hinge's `ReservedRegion(.division)` frame in the
    ///     geometry proxy's physical left-to-right coordinate space, if any.
    static func resolve(
        isRegularWidth: Bool,
        width: CGFloat,
        height: CGFloat,
        leadingInset: CGFloat,
        trailingInset: CGFloat,
        isRightToLeft: Bool = false,
        division: CGRect?
    ) -> ContentSplitLayout? {
        guard isRegularWidth, width > 0 else { return nil }

        let leadingWidth: CGFloat
        let gapWidth: CGFloat
        let trailingWidth: CGFloat

        if let division {
            // Only a vertical hinge can separate side-by-side columns.
            guard division.height > division.width else { return nil }
            let physicalLeft = division.minX
            let physicalRight = width - division.maxX
            gapWidth = division.width
            leadingWidth = isRightToLeft ? physicalRight : physicalLeft
            trailingWidth = isRightToLeft ? physicalLeft : physicalRight
        } else {
            // Without a reported division region, only split landscape/wide
            // canvases (e.g. Duo book orientation 951x669) so tall portrait
            // canvases with a horizontal fold never split side by side.
            guard height <= 0 || width > height else { return nil }
            let hingeX = (width + leadingInset + trailingInset) / 2 - leadingInset
            gapWidth = fallbackGapWidth
            leadingWidth = hingeX - gapWidth / 2
            trailingWidth = width - (hingeX + gapWidth / 2)
        }

        guard leadingWidth >= minimumColumnWidth,
              trailingWidth >= minimumColumnWidth,
              gapWidth >= 0 else {
            return nil
        }

        return ContentSplitLayout(
            leadingWidth: leadingWidth,
            gapWidth: gapWidth,
            trailingWidth: trailingWidth
        )
    }

    #if os(iOS)
    /// Reads the hinge division region including inactive folds (device lying
    /// flat) so book-mode columns stay anchored as the hinge moves.
    static func division(in proxy: GeometryProxy) -> CGRect? {
        #if canImport(SwiftUI, _version: 8.0.85)
        if #available(iOS 27.1, *) {
            return proxy.reservedRegions(kind: .division, options: .includeInactive).first?.frame
        }
        #endif
        return nil
    }
    #endif
}

/// Top-and-bottom split layout for Flex / Tabletop posture (an active
/// horizontal hinge where the upper display is propped up and the lower
/// display rests flat). `nil` when lying flat or in vertical book posture.
struct ContentFlexLayout: Equatable {
    static let defaultMinimumTopHeight: CGFloat = 180
    static let defaultMinimumBottomHeight: CGFloat = 180

    let topHeight: CGFloat
    let gapHeight: CGFloat
    let bottomHeight: CGFloat

    static func resolve(
        height: CGFloat,
        division: CGRect?,
        minimumTopHeight: CGFloat = defaultMinimumTopHeight,
        minimumBottomHeight: CGFloat = defaultMinimumBottomHeight
    ) -> ContentFlexLayout? {
        guard height > 0, let division else { return nil }
        // Only an active horizontal fold separates top and bottom halves.
        guard division.width > division.height else { return nil }

        let topHeight = division.minY
        let gapHeight = division.height
        let bottomHeight = height - division.maxY

        guard topHeight >= minimumTopHeight,
              bottomHeight >= minimumBottomHeight,
              gapHeight >= 0 else {
            return nil
        }

        return ContentFlexLayout(
            topHeight: topHeight,
            gapHeight: gapHeight,
            bottomHeight: bottomHeight
        )
    }

    #if os(iOS)
    /// Reads only *active* division regions (excluding flat posture) so
    /// Tabletop / Flex layout engages only when the hinge is physically bent.
    static func activeDivision(in proxy: GeometryProxy) -> CGRect? {
        #if canImport(SwiftUI, _version: 8.0.85)
        if #available(iOS 27.1, *) {
            return proxy.reservedRegions(kind: .division, options: []).first?.frame
        }
        #endif
        return nil
    }
    #endif
}

/// Hinge gap between side-by-side book-mode columns. Matrix renders a crisp
/// 1px hairline at the hinge center; Liquid Glass stays transparent over the
/// root gradient.
struct ContentColumnGap: View {
    let width: CGFloat

    @Environment(\.appTheme) private var theme
    @Environment(\.displayScale) private var displayScale
    @ThemedPalette private var palette

    var body: some View {
        Color.clear
            .frame(width: width)
            .overlay {
                if !theme.usesGlassChrome {
                    Rectangle()
                        .fill(palette.divider)
                        .frame(width: 1 / max(displayScale, 1))
                }
            }
            .accessibilityHidden(true)
    }
}

/// Hinge gap between top and bottom Flex / Tabletop halves.
struct ContentRowGap: View {
    let height: CGFloat

    @Environment(\.appTheme) private var theme
    @Environment(\.displayScale) private var displayScale
    @ThemedPalette private var palette

    var body: some View {
        Color.clear
            .frame(height: height)
            .overlay {
                if !theme.usesGlassChrome {
                    Rectangle()
                        .fill(palette.divider)
                        .frame(height: 1 / max(displayScale, 1))
                }
            }
            .accessibilityHidden(true)
    }
}

private struct ContentFlexLayoutEnvironmentKey: EnvironmentKey {
    static let defaultValue: ContentFlexLayout? = nil
}

private struct IsSplitLayoutEnvironmentKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    /// Active horizontal-fold Tabletop layout when the device is bent in flex
    /// posture, or `nil` otherwise.
    var contentFlexLayout: ContentFlexLayout? {
        get { self[ContentFlexLayoutEnvironmentKey.self] }
        set { self[ContentFlexLayoutEnvironmentKey.self] = newValue }
    }

    /// True when the root container is presenting the side-by-side book split
    /// layout (iPhone Duo inner display).
    var isSplitLayout: Bool {
        get { self[IsSplitLayoutEnvironmentKey.self] }
        set { self[IsSplitLayoutEnvironmentKey.self] = newValue }
    }
}
