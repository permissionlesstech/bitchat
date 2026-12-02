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
        XCTAssertEqual(TopCornerClearance.padding(forReach: reachProMax, contentInset: 14), 0)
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
}
