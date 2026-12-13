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
struct TopCornerClearance: Equatable, Sendable {
    fileprivate struct CornerArc: Equatable, Sendable {
        static let zero = CornerArc(radius: 0, safeTop: 0, safeSideInset: 0)

        let radius: CGFloat
        let safeTop: CGFloat
        let safeSideInset: CGFloat

        init(radius: CGFloat, safeTop: CGFloat = 0, safeSideInset: CGFloat = 0) {
            let clampedRadius = max(0, radius)
            let clampedTop = max(0, safeTop)
            let clampedSide = max(0, safeSideInset)
            let reachAtTop = Self.rawPadding(
                radius: clampedRadius,
                safeTop: clampedTop,
                safeSideInset: clampedSide,
                contentTopOffset: 0,
                baseInset: 0
            )
            // Circular intrusion strictly decreases as y grows past `safeTop`,
            // so a corner already cleared at `y = safeTop` has zero reach at
            // every positive vertical offset and normalizes to `.zero`.
            if reachAtTop > 0 {
                self.radius = clampedRadius
                self.safeTop = clampedTop
                self.safeSideInset = clampedSide
            } else {
                self.radius = 0
                self.safeTop = 0
                self.safeSideInset = 0
            }
        }

        init(corner: CGSize, safeTop: CGFloat, safeSideInset: CGFloat) {
            // Ignore rectangular system cutouts (e.g. Duo's 84x124 status column)
            // which are already excluded by safeAreaInsets.
            guard corner.width > 0, corner.height > 0,
                  abs(corner.width - corner.height) <= 1 else {
                self = .zero
                return
            }
            self.init(
                radius: (corner.width + corner.height) / 2,
                safeTop: safeTop,
                safeSideInset: safeSideInset
            )
        }

        func padding(contentTopOffset: CGFloat = 0, baseInset: CGFloat = 0) -> CGFloat {
            Self.rawPadding(
                radius: radius,
                safeTop: safeTop,
                safeSideInset: safeSideInset,
                contentTopOffset: contentTopOffset,
                baseInset: baseInset
            )
        }

        private static func rawPadding(
            radius: CGFloat,
            safeTop: CGFloat,
            safeSideInset: CGFloat,
            contentTopOffset: CGFloat,
            baseInset: CGFloat
        ) -> CGFloat {
            guard radius > 0 else { return 0 }
            let effectiveY = max(0, safeTop) + max(0, contentTopOffset)
            guard radius > effectiveY else { return 0 }
            let dy = radius - effectiveY
            let horizontalIntrusion = radius - sqrt(max(0, radius * radius - dy * dy))
            let safeAreaReach = max(0, horizontalIntrusion - max(0, safeSideInset))
            return max(0, safeAreaReach - max(0, baseInset))
        }
    }

    static let zero = TopCornerClearance(leadingArc: .zero, trailingArc: .zero)

    private let leadingArc: CornerArc
    private let trailingArc: CornerArc

    fileprivate init(leadingArc: CornerArc, trailingArc: CornerArc) {
        self.leadingArc = leadingArc
        self.trailingArc = trailingArc
    }

    init(leading: CGFloat, trailing: CGFloat) {
        self.leadingArc = CornerArc(radius: leading)
        self.trailingArc = CornerArc(radius: trailing)
    }

    /// Horizontal reach into the safe area at `y = safeTop` (`contentTopOffset = 0`).
    var leading: CGFloat {
        leadingArc.padding()
    }

    /// Horizontal reach into the safe area at `y = safeTop` (`contentTopOffset = 0`).
    var trailing: CGFloat {
        trailingArc.padding()
    }

    /// Clearance for the leading column of a two-column split (only its outer
    /// leading edge touches the display bezel).
    var forLeadingPane: TopCornerClearance {
        TopCornerClearance(leadingArc: leadingArc, trailingArc: .zero)
    }

    /// Clearance for the trailing column of a two-column split (only its outer
    /// trailing edge touches the display bezel).
    var forTrailingPane: TopCornerClearance {
        TopCornerClearance(leadingArc: .zero, trailingArc: trailingArc)
    }

    /// Extra leading padding for content starting `contentTopOffset` points
    /// below the top edge of the safe area, evaluated against the physical
    /// corner arc rather than treating post-inset `leading` reach as a circle
    /// radius.
    func leadingPadding(contentTopOffset: CGFloat, baseInset: CGFloat) -> CGFloat {
        leadingArc.padding(contentTopOffset: contentTopOffset, baseInset: baseInset)
    }

    /// Extra trailing padding for content starting `contentTopOffset` points
    /// below the top edge of the safe area, evaluated against the physical
    /// corner arc rather than treating post-inset `trailing` reach as a circle
    /// radius.
    func trailingPadding(contentTopOffset: CGFloat, baseInset: CGFloat) -> CGFloat {
        trailingArc.padding(contentTopOffset: contentTopOffset, baseInset: baseInset)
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
        let left = CornerArc(
            corner: topLeading,
            safeTop: safeArea.top,
            safeSideInset: isRightToLeft ? safeArea.trailing : safeArea.leading
        )
        let right = CornerArc(
            corner: topTrailing,
            safeTop: safeArea.top,
            safeSideInset: isRightToLeft ? safeArea.leading : safeArea.trailing
        )
        self.init(
            leadingArc: isRightToLeft ? right : left,
            trailingArc: isRightToLeft ? left : right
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

    /// Computes exact horizontal intrusion of a circular display corner of
    /// radius `R` at `y = safeTop`:
    /// `intrusion = R - sqrt(R^2 - (R - safeTop)^2)` minus `safeSideInset`.
    static func reach(
        of corner: CGSize,
        safeTop: CGFloat,
        safeSideInset: CGFloat
    ) -> CGFloat {
        CornerArc(corner: corner, safeTop: safeTop, safeSideInset: safeSideInset).padding()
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
