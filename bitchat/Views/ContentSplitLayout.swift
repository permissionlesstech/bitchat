//
// ContentSplitLayout.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

/// Side-by-side two-column layout for wide displays (iPad, macOS, and iPhone
/// Duo inner display in book orientation). On foldable displays, columns split
/// along the physical hinge so neither pane straddles the fold; on iPad and
/// macOS, columns use balanced master-detail proportions with a compact gap.
/// `nil` keeps the single-column layout.
struct ContentSplitLayout: Equatable {
    /// Narrower than this, timelines and people/chat views become cramped.
    static let minimumColumnWidth: CGFloat = 340
    /// Hinge margin gap (20pt per side) used before the system reports a
    /// `ReservedRegion(.division)` or on toolchains prior to iOS 27.1, so
    /// columns do not shift when the first region arrives.
    static let fallbackGapWidth: CGFloat = 40
    /// Two-column gap on wide iPad and macOS windows (no physical hinge).
    static let desktopGapWidth: CGFloat = 12
    /// Upper bound on the master leading column on wide macOS windows so
    /// ultra-wide canvases give extra horizontal space to the active
    /// conversation, globe, or feed pane.
    static let maximumDesktopLeadingWidth: CGFloat = 440
    /// Minimum iPad canvas width before engaging side-by-side two-column mode.
    /// Portrait iPad mini (744pt), iPad Air / 10th gen (820pt), and 11" iPad
    /// Pro (834pt) stay in a spacious single-column layout instead of squeezing
    /// a 340pt column narrower than an iPhone, while 13" iPad portrait (1024pt)
    /// and all iPad landscapes (1080–1366pt) render side-by-side panes.
    static let minimumPadSplitWidth: CGFloat = 900
    /// Minimum leading column width on iPad split layouts so top-bar chrome,
    /// the composer placeholder, and Places cards never truncate or clip.
    static let minimumPadLeadingWidth: CGFloat = 410
    /// Minimum trailing column width on iPad split layouts.
    static let minimumPadTrailingWidth: CGFloat = 420
    /// Upper bound on the leading column on wide iPad landscapes.
    static let maximumPadLeadingWidth: CGFloat = 460

    let leadingWidth: CGFloat
    let gapWidth: CGFloat
    let trailingWidth: CGFloat

    /// Resolves a native two-column layout for wide iPad canvases, keeping
    /// portrait 744–834pt iPads and narrow multitasking windows in single-column
    /// mode while giving landscape iPads and 13" portrait iPads generous panes.
    static func resolvePad(
        width: CGFloat,
        height: CGFloat
    ) -> ContentSplitLayout? {
        guard width >= minimumPadSplitWidth, height > 0 else { return nil }
        let usableWidth = width - desktopGapWidth
        let preferredLeading = floor(width * 0.40)
        let leadingWidth = min(
            max(preferredLeading, minimumPadLeadingWidth),
            min(maximumPadLeadingWidth, usableWidth - minimumPadTrailingWidth)
        )
        let trailingWidth = usableWidth - leadingWidth
        guard leadingWidth >= minimumPadLeadingWidth,
              trailingWidth >= minimumPadTrailingWidth else {
            return nil
        }
        return ContentSplitLayout(
            leadingWidth: leadingWidth,
            gapWidth: desktopGapWidth,
            trailingWidth: trailingWidth
        )
    }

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
    ///   - isPad: Whether the host device idiom is `.pad` (uses `resolvePad`
    ///     with no hinge gap and spacious column floors).
    ///   - division: The hinge's `ReservedRegion(.division)` frame in the
    ///     geometry proxy's physical left-to-right coordinate space, if any.
    static func resolve(
        isRegularWidth: Bool,
        width: CGFloat,
        height: CGFloat,
        leadingInset: CGFloat,
        trailingInset: CGFloat,
        isRightToLeft: Bool = false,
        isPad: Bool = false,
        division: CGRect?
    ) -> ContentSplitLayout? {
        guard isRegularWidth, width > 0, height > 0 else { return nil }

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
        } else if isPad {
            return resolvePad(width: width, height: height)
        } else {
            // Without a reported division region, only split landscape/wide
            // canvases (e.g. Duo book orientation 951x669) so tall portrait
            // canvases with a horizontal fold never split side by side.
            guard width > height else { return nil }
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

#if os(iOS)
/// Edge where iPhone Duo's system vertical bar resides, expressed in SwiftUI
/// layout-direction coordinates (`leading` / `trailing`).
enum VerticalRailEdge: Equatable, Sendable {
    case leading
    case trailing
}

/// Resolved geometry for the vertical chrome rail rendered inside iPhone Duo's
/// system vertical-bar safe-area column (84pt on iOS 27.1+ Duo displays).
/// `nil` on devices/orientations without a system vertical bar (standard
/// iPhones, iPads, macOS, or Duo postures without a vertical bar).
struct DuoVerticalRailLayout: Equatable, Sendable {
    /// Minimum safe-area width on the vertical-bar edge before placing chrome
    /// inside it (iPhone Duo's vertical bar column is 84pt).
    static let minimumRailWidth: CGFloat = 64
    /// Native Liquid Glass vertical capsule width matching iOS 27.1+ system
    /// vertical bars (Files, Contacts, Messages).
    static let capsuleWidth: CGFloat = 48
    /// Distance from the outer display bezel to the capsule edge so the 48pt
    /// capsule (radius 24pt) aligns dead-center beneath the camera/clock/dial
    /// and concentrically inside the display's 55–59pt rounded corners.
    static let outerEdgeMargin: CGFloat = 24
    /// Minimum top clearance below the vertical status bar + signal/battery
    /// dial (camera + clock + dial ends around y ≈ 151pt on iPhone Duo;
    /// 174pt matches Apple's native vertical bar origin in Contacts/Files).
    static let minimumTopClearance: CGFloat = 174
    /// Distance from the bottom bezel edge so the bottom 48pt capsule curves
    /// concentrically with the display's rounded bottom corner (matching
    /// Apple's native vertical bars at 24pt from the bottom and outer edges).
    static let bottomMargin: CGFloat = 24
    /// Button diameter inside vertical rail capsules.
    static let buttonSize: CGFloat = 40
    /// Vertical spacing between adjacent buttons inside a rail capsule.
    static let buttonSpacing: CGFloat = 2
    /// Inner padding on all sides of a rail capsule.
    static let capsulePadding: CGFloat = 4
    /// Minimum height needed to display a scrollable contextual-actions capsule.
    static let minimumActionsCapsuleHeight: CGFloat = 56
    /// Minimum vertical separation between the contextual-actions capsule and
    /// the bottom tab switcher capsule when both are visible.
    static let minimumCapsuleGap: CGFloat = 10
    /// Minimum available rail height below `topClearance` needed to display
    /// the bottom 4-tab switcher alongside contextual actions (`56 + 10 + 174`),
    /// collapsing when the software keyboard lifts the rail.
    static let minimumHeightForTabs: CGFloat = 240

    /// Natural vertical height of a capsule holding `itemCount` circular buttons.
    static func capsuleHeight(
        itemCount: Int,
        buttonSize: CGFloat = buttonSize
    ) -> CGFloat {
        guard itemCount > 0 else { return 0 }
        return CGFloat(itemCount) * buttonSize
            + CGFloat(max(0, itemCount - 1)) * buttonSpacing
            + capsulePadding * 2
    }

    /// Minimum available height needed to render the bottom tab switcher capsule
    /// without overflowing `bottomPadding`.
    static func minimumHeightForTabs(
        tabCount: Int,
        hasActions: Bool,
        buttonSize: CGFloat = buttonSize
    ) -> CGFloat {
        let tabsHeight = capsuleHeight(itemCount: tabCount, buttonSize: buttonSize)
        guard tabsHeight > 0 else { return 0 }
        return hasActions
            ? (minimumActionsCapsuleHeight + minimumCapsuleGap + tabsHeight)
            : tabsHeight
    }

    /// Whether the bottom tab switcher capsule fits within `availableHeight`.
    static func showsTabSwitcher(
        availableHeight: CGFloat,
        tabCount: Int = 4,
        hasActions: Bool,
        buttonSize: CGFloat = buttonSize
    ) -> Bool {
        tabCount > 0 && availableHeight >= minimumHeightForTabs(
            tabCount: tabCount,
            hasActions: hasActions,
            buttonSize: buttonSize
        )
    }

    /// Maximum height allotted to the contextual-actions capsule so it never
    /// collides with the bottom tab switcher or overflows `bottomPadding`.
    static func actionsMaxHeight(
        availableHeight: CGFloat,
        tabCount: Int = 4,
        showsTabs: Bool,
        buttonSize: CGFloat = buttonSize
    ) -> CGFloat {
        let clampedHeight = max(0, availableHeight)
        guard showsTabs else { return clampedHeight }
        let reserved = capsuleHeight(itemCount: tabCount, buttonSize: buttonSize) + minimumCapsuleGap
        return max(minimumActionsCapsuleHeight, clampedHeight - reserved)
    }

    let edge: VerticalRailEdge
    /// Total safe-area width reserved by the system on `edge` (typically 84pt).
    let width: CGFloat
    /// Top padding inside the rail so controls begin cleanly below the camera,
    /// vertical clock, and status dial.
    let topClearance: CGFloat
    /// Padding on the outer (display-bezel) side of the 48pt capsule.
    let outerPadding: CGFloat
    /// Padding on the inner (content-facing) side of the 48pt capsule.
    let innerPadding: CGFloat
    /// Bottom padding inside the rail.
    let bottomPadding: CGFloat

    /// Leading padding in layout-direction coordinates inside the rail frame.
    var leadingPadding: CGFloat {
        edge == .trailing ? innerPadding : outerPadding
    }

    /// Trailing padding in layout-direction coordinates inside the rail frame.
    var trailingPadding: CGFloat {
        edge == .trailing ? outerPadding : innerPadding
    }

    /// Container safe-area edges ignored by the rail overlay so it occupies
    /// the full vertical bar column while still respecting keyboard safe area.
    var ignoredSafeAreaEdges: Edge.Set {
        edge == .trailing ? [.top, .bottom, .trailing] : [.top, .bottom, .leading]
    }

    /// Resolves the vertical rail geometry from the system's preferred
    /// `toolbarVerticalEdge`, root `safeAreaInsets`, and any `.occlusion`
    /// reserved regions overlapping the rail column.
    static func resolve(
        preferredEdge: VerticalRailEdge?,
        safeArea: EdgeInsets,
        containerWidth: CGFloat,
        isRightToLeft: Bool = false,
        occlusions: [CGRect] = [],
        statusCornerHeight: CGFloat = 0
    ) -> DuoVerticalRailLayout? {
        guard let edge = preferredEdge else { return nil }
        let railWidth = (edge == .trailing) ? safeArea.trailing : safeArea.leading
        guard railWidth >= minimumRailWidth else { return nil }

        let totalWidth = containerWidth + safeArea.leading + safeArea.trailing
        let railIsPhysicalRight = (edge == .trailing) != isRightToLeft
        let railMinX: CGFloat = railIsPhysicalRight ? (totalWidth - railWidth) : 0
        let railMaxX: CGFloat = railIsPhysicalRight ? totalWidth : railWidth

        let physicalLeftInset = isRightToLeft ? safeArea.trailing : safeArea.leading
        var deepestOcclusionY: CGFloat = 0
        for rect in occlusions {
            let shiftedMinX = rect.minX + physicalLeftInset
            let shiftedMaxX = rect.maxX + physicalLeftInset
            let overlapsRail = shiftedMaxX > railMinX && shiftedMinX < railMaxX
            if overlapsRail && (rect.minY + safeArea.top) < 260 {
                deepestOcclusionY = max(deepestOcclusionY, rect.maxY + safeArea.top)
            }
        }

        // `containerCornerInsets` on the status-bar corner and
        // `ReservedRegion(.occlusion).frame` both include system margins, so
        // take the max directly without double-padding below the status dial.
        let topClearance = max(
            minimumTopClearance,
            statusCornerHeight,
            deepestOcclusionY
        )

        let availableHorizontal = max(0, railWidth - capsuleWidth)
        let outerPadding = min(outerEdgeMargin, floor(availableHorizontal * 0.67))
        let innerPadding = max(0, availableHorizontal - outerPadding)
        let bottomPadding = bottomMargin

        return DuoVerticalRailLayout(
            edge: edge,
            width: railWidth,
            topClearance: topClearance,
            outerPadding: outerPadding,
            innerPadding: innerPadding,
            bottomPadding: bottomPadding
        )
    }

    /// Reads active system occlusion regions (camera cutout / vertical status
    /// bar) on iOS 27.1+.
    static func occlusions(in proxy: GeometryProxy) -> [CGRect] {
        #if canImport(SwiftUI, _version: 8.0.85)
        if #available(iOS 27.1, *) {
            return proxy.reservedRegions(kind: .occlusion, options: []).map(\.frame)
        }
        #endif
        return []
    }

    /// Reads the non-square status-column corner height on the rail edge when
    /// reported via `containerCornerInsets` (e.g. Duo's 84×124 status column).
    static func statusCornerHeight(
        in proxy: GeometryProxy,
        edge: VerticalRailEdge,
        isRightToLeft: Bool
    ) -> CGFloat {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            let corners = proxy.containerCornerInsets
            let isPhysicalRight = (edge == .trailing) != isRightToLeft
            let corner = isPhysicalRight ? corners.topTrailing : corners.topLeading
            if abs(corner.width - corner.height) > 1 {
                return corner.height
            }
        }
        #endif
        return 0
    }
}
#endif

extension EnvironmentValues {
    /// Active horizontal-fold Tabletop layout when the device is bent in flex
    /// posture, or `nil` otherwise.
    @Entry var contentFlexLayout: ContentFlexLayout?

    /// True when the root container is presenting the side-by-side book split
    /// layout (iPhone Duo inner display).
    @Entry var isSplitLayout = false

    /// True when root navigation and tab actions are hosted in iPhone Duo's
    /// system vertical bar column so views drop redundant horizontal top-bar
    /// chrome.
    @Entry var usesVerticalChromeRail = false
}
