//
// TopCornerClearance.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

/// Horizontal reach of a display's top rounded corners into the top bar,
/// expressed in layout direction (`leading` / `trailing`).
///
/// On displays with zero top safe-area inset and large corner radii (such as
/// iPhone Duo's 55pt inner display corners), top bar buttons need extra inset
/// to avoid clipping into the rounded bezel. On notch iPhones where the corner
/// radius barely exceeds `safeAreaInsets.top` (e.g. 47.33pt vs 47pt), exact
/// circular-arc intrusion keeps the bar at full width instead of stripping
/// ~70–83pt from both sides.
struct TopCornerClearance: Equatable {
    static let zero = TopCornerClearance(leading: 0, trailing: 0)

    let leading: CGFloat
    let trailing: CGFloat

    /// Clearance for the leading column of a two-column split (only its outer
    /// leading edge touches the display bezel).
    var forLeadingPane: TopCornerClearance {
        TopCornerClearance(leading: leading, trailing: 0)
    }

    /// Clearance for the trailing column of a two-column split (only its outer
    /// trailing edge touches the display bezel).
    var forTrailingPane: TopCornerClearance {
        TopCornerClearance(leading: 0, trailing: trailing)
    }
}

extension TopCornerClearance {
    /// Resolves top-corner clearance from container corner radii and safe-area
    /// insets.
    ///
    /// - Parameters:
    ///   - topLeading: `containerCornerInsets.topLeading`.
    ///   - topTrailing: `containerCornerInsets.topTrailing`.
    ///   - safeArea: Safe-area insets of the root geometry proxy.
    ///   - isRightToLeft: Whether `layoutDirection == .rightToLeft`.
    init(
        topLeading: CGSize,
        topTrailing: CGSize,
        safeArea: EdgeInsets,
        isRightToLeft: Bool
    ) {
        // Pair each corner with the safe-area inset on its physical side.
        // Non-square corner regions (such as Duo's 84x124 vertical status-bar
        // column) are ignored because the safe area already excludes them.
        let left = Self.reach(
            of: topLeading,
            safeTop: safeArea.top,
            safeSideInset: isRightToLeft ? safeArea.trailing : safeArea.leading
        )
        let right = Self.reach(
            of: topTrailing,
            safeTop: safeArea.top,
            safeSideInset: isRightToLeft ? safeArea.leading : safeArea.trailing
        )
        self.init(
            leading: isRightToLeft ? right : left,
            trailing: isRightToLeft ? left : right
        )
    }

    #if os(iOS)
    /// Reads corner clearance from a root `GeometryProxy` (iOS 26+ reports
    /// `containerCornerInsets`; earlier OS versions return `.zero`).
    static func from(
        proxy: GeometryProxy,
        isRightToLeft: Bool
    ) -> TopCornerClearance {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            let corners = proxy.containerCornerInsets
            return TopCornerClearance(
                topLeading: corners.topLeading,
                topTrailing: corners.topTrailing,
                safeArea: proxy.safeAreaInsets,
                isRightToLeft: isRightToLeft
            )
        }
        #endif
        return .zero
    }
    #endif

    /// Extra horizontal padding for a bar whose content already sits
    /// `contentInset` points inside the display edge.
    static func padding(forReach reach: CGFloat, contentInset: CGFloat) -> CGFloat {
        max(0, reach - contentInset)
    }

    /// Extra horizontal padding for content starting `contentTopOffset` points
    /// below the top edge of the safe area, avoiding full-radius over-insetting
    /// on zero-top-inset curved displays (e.g. Duo's 55pt bezel only intrudes
    /// ~18pt at y = 14pt, not the full 55pt).
    static func contentPadding(
        forCornerRadius reach: CGFloat,
        contentTopOffset: CGFloat,
        baseInset: CGFloat
    ) -> CGFloat {
        guard reach > 0 else { return 0 }
        let effectiveY = max(0, contentTopOffset)
        guard reach > effectiveY else { return 0 }
        let dy = reach - effectiveY
        let arcIntrusion = reach - sqrt(max(0, reach * reach - dy * dy))
        return max(0, arcIntrusion - max(0, baseInset))
    }

    /// Computes exact horizontal intrusion of a circular display corner of
    /// radius `R` at `y = safeTop`:
    /// `intrusion = R - sqrt(R^2 - (R - safeTop)^2)` minus `safeSideInset`.
    static func reach(
        of corner: CGSize,
        safeTop: CGFloat,
        safeSideInset: CGFloat
    ) -> CGFloat {
        // Ignore rectangular system cutouts (e.g. Duo's 84x124 status column)
        // which are already excluded by safeAreaInsets.
        guard corner.width > 0, corner.height > 0 else { return 0 }
        guard abs(corner.width - corner.height) <= 1 else { return 0 }

        let radius = (corner.width + corner.height) / 2
        let clampedSafeTop = max(0, safeTop)
        guard radius > clampedSafeTop else { return 0 }

        let dy = radius - clampedSafeTop
        let horizontalIntrusion = radius - sqrt(max(0, radius * radius - dy * dy))
        return max(0, horizontalIntrusion - max(0, safeSideInset))
    }
}

private struct TopCornerClearanceEnvironmentKey: EnvironmentKey {
    static let defaultValue: TopCornerClearance = .zero
}

extension EnvironmentValues {
    var topCornerClearance: TopCornerClearance {
        get { self[TopCornerClearanceEnvironmentKey.self] }
        set { self[TopCornerClearanceEnvironmentKey.self] = newValue }
    }
}
