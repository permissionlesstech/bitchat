//
// TopCornerClearanceTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI
import XCTest
@testable import bitchat

final class TopCornerClearanceTests: XCTestCase {
    func test_duoInnerDisplayZeroTopInsetPadsFullCornerRadius() {
        let clearance = TopCornerClearance(
            topLeading: CGSize(width: 55, height: 55),
            topTrailing: CGSize(width: 55, height: 55),
            safeArea: EdgeInsets(top: 0, leading: 0, bottom: 20, trailing: 84),
            isRightToLeft: false
        )
        XCTAssertEqual(clearance.leading, 55, accuracy: 0.01)
        // Trailing corner is already inside the 84pt status column safe area.
        XCTAssertEqual(clearance.trailing, 0, accuracy: 0.01)
        XCTAssertEqual(clearance.forLeadingPane, TopCornerClearance(leading: 55, trailing: 0))
        XCTAssertEqual(clearance.forTrailingPane, TopCornerClearance(leading: 0, trailing: 0))
    }

    func test_notchIPhoneCircularArcIntrusionDoesNotCrushHeader() {
        // iPhone 12/13/14/16e: R = 47.33pt, safeTop = 47pt -> actual arc intrusion is ~0.001pt,
        // NOT 47.33pt on both sides.
        let reachStandard = TopCornerClearance.reach(
            of: CGSize(width: 47.33, height: 47.33),
            safeTop: 47,
            safeSideInset: 0
        )
        XCTAssertLessThan(reachStandard, 0.05)

        // iPhone 12/13 Pro Max / 14 Plus: R = 53.33pt, safeTop = 47pt -> actual arc intrusion is ~0.38pt.
        let reachProMax = TopCornerClearance.reach(
            of: CGSize(width: 53.33, height: 53.33),
            safeTop: 47,
            safeSideInset: 0
        )
        XCTAssertLessThan(reachProMax, 1.0)
        let proMaxClearance = TopCornerClearance(
            topLeading: CGSize(width: 53.33, height: 53.33),
            topTrailing: CGSize(width: 53.33, height: 53.33),
            safeArea: EdgeInsets(top: 47, leading: 0, bottom: 34, trailing: 0),
            isRightToLeft: false
        )
        XCTAssertEqual(proMaxClearance.leadingPadding(contentTopOffset: 0, baseInset: 14), 0)
    }

    func test_nonSquareStatusColumnCutoutIsIgnored() {
        // Duo's 84x124 vertical status bar column is non-square and already excluded by safeAreaInsets.
        let reach = TopCornerClearance.reach(
            of: CGSize(width: 84, height: 124),
            safeTop: 0,
            safeSideInset: 0
        )
        XCTAssertEqual(reach, 0)
    }

    func test_rtlPairsCornersWithPhysicalSideSafeInsets() {
        let clearance = TopCornerClearance(
            topLeading: CGSize(width: 55, height: 55),
            topTrailing: CGSize(width: 55, height: 55),
            safeArea: EdgeInsets(top: 0, leading: 84, bottom: 20, trailing: 0),
            isRightToLeft: true
        )
        // Physical right (leading in RTL) is behind 84pt safeArea.leading -> 0.
        // Physical left (trailing in RTL) has 0 safeArea.trailing -> 55.
        XCTAssertEqual(clearance.leading, 0, accuracy: 0.01)
        XCTAssertEqual(clearance.trailing, 55, accuracy: 0.01)
    }

    func test_contentPaddingEvaluatesCircularArcAtVerticalOffset() {
        let duoClearance = TopCornerClearance(leading: 55, trailing: 0)

        // Duo 55pt corner at y = 14pt intrudes ~18.34pt (not 55pt), so a header
        // with 16pt base inset only needs ~2.34pt extra instead of 39pt.
        let headerExtra = duoClearance.leadingPadding(
            contentTopOffset: 14,
            baseInset: 16
        )
        let radius: CGFloat = 55
        let dy: CGFloat = 41
        let expectedExtra: CGFloat = radius - sqrt(radius * radius - dy * dy) - 16
        XCTAssertEqual(headerExtra, expectedExtra, accuracy: 0.05)
        XCTAssertLessThan(headerExtra, 4.0)

        // Floating glass AppTopBar already has >= 24pt inset, which clears the
        // ~22pt arc at y = 11pt with zero extra inner squeeze.
        let glassBarExtra = duoClearance.leadingPadding(
            contentTopOffset: 11,
            baseInset: 24
        )
        XCTAssertEqual(glassBarExtra, 0, accuracy: 0.01)

        // Standard notch iPhone sub-point reach needs zero extra padding.
        let notchClearance = TopCornerClearance(leading: 0.38, trailing: 0)
        XCTAssertEqual(
            notchClearance.leadingPadding(
                contentTopOffset: 11,
                baseInset: 14
            ),
            0,
            accuracy: 0.01
        )
    }

    func test_offsetPaddingUsesTrueCornerArcWhenSafeAreaInsetsAreNonZero() {
        // R = 55pt with safeTop = 10pt: reach at y = 10pt is ~23.38pt, while at
        // contentTopOffset = 14pt (physical y = 24pt) true bezel intrusion is:
        // 55 - sqrt(55^2 - (55 - 24)^2) = 55 - sqrt(3025 - 961) ≈ 9.57pt.
        // Treating `leading` (~23.38pt) as a circle radius starting at y = 0
        // under-pads to ~1.96pt instead of ~9.57pt.
        let withTopInset = TopCornerClearance(
            topLeading: CGSize(width: 55, height: 55),
            topTrailing: CGSize(width: 55, height: 55),
            safeArea: EdgeInsets(top: 10, leading: 0, bottom: 20, trailing: 84),
            isRightToLeft: false
        )
        let expectedTopInsetIntrusion: CGFloat = 55 - sqrt(55 * 55 - 31 * 31)
        XCTAssertEqual(
            withTopInset.leadingPadding(contentTopOffset: 14, baseInset: 0),
            expectedTopInsetIntrusion,
            accuracy: 0.01
        )
        XCTAssertEqual(
            withTopInset.leadingPadding(contentTopOffset: 14, baseInset: 4),
            expectedTopInsetIntrusion - 4,
            accuracy: 0.01
        )
        XCTAssertEqual(withTopInset.trailingPadding(contentTopOffset: 14, baseInset: 0), 0, accuracy: 0.01)

        // R = 55pt with safeSideInset = 15pt (safeTop = 0): reach at y = 0 is 40pt,
        // while at y = 14pt physical intrusion is ~18.34pt, leaving ~3.34pt inside
        // the 15pt side safe area (not ~9.60pt from a 40pt-radius circle).
        let withSideInset = TopCornerClearance(
            topLeading: CGSize(width: 55, height: 55),
            topTrailing: .zero,
            safeArea: EdgeInsets(top: 0, leading: 15, bottom: 20, trailing: 0),
            isRightToLeft: false
        )
        let expectedSideInsetIntrusion: CGFloat = (55 - sqrt(55 * 55 - 41 * 41)) - 15
        XCTAssertEqual(
            withSideInset.leadingPadding(contentTopOffset: 14, baseInset: 0),
            expectedSideInsetIntrusion,
            accuracy: 0.01
        )
        XCTAssertEqual(
            withSideInset.forLeadingPane.leadingPadding(contentTopOffset: 14, baseInset: 2),
            expectedSideInsetIntrusion - 2,
            accuracy: 0.01
        )
        XCTAssertEqual(
            withSideInset.forTrailingPane.leadingPadding(contentTopOffset: 14, baseInset: 0),
            0,
            accuracy: 0.01
        )

        // RTL mirrors physical corners and preserves the true arc on `forTrailingPane`.
        let rtlWithTopInset = TopCornerClearance(
            topLeading: CGSize(width: 55, height: 55),
            topTrailing: CGSize(width: 55, height: 55),
            safeArea: EdgeInsets(top: 10, leading: 84, bottom: 20, trailing: 0),
            isRightToLeft: true
        )
        XCTAssertEqual(rtlWithTopInset.leadingPadding(contentTopOffset: 14, baseInset: 0), 0, accuracy: 0.01)
        XCTAssertEqual(
            rtlWithTopInset.forTrailingPane.trailingPadding(contentTopOffset: 14, baseInset: 16),
            max(0, expectedTopInsetIntrusion - 16),
            accuracy: 0.01
        )
    }
}
