//
// ContentSplitLayoutTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CoreGraphics
import XCTest
@testable import bitchat

final class ContentSplitLayoutTests: XCTestCase {
    func test_compactWidthNeverSplits() {
        let layout = ContentSplitLayout.resolve(
            isRegularWidth: false,
            width: 951,
            height: 669,
            leadingInset: 0,
            trailingInset: 0,
            division: CGRect(x: 455.5, y: 0, width: 40, height: 669)
        )
        XCTAssertNil(layout)
    }

    func test_verticalDivisionSplitsAlongHingeInLTR() throws {
        // Duo inner display: 1000pt window with 84pt right status column ->
        // 916pt content width, hinge at physical x = 480...520.
        let layout = try XCTUnwrap(ContentSplitLayout.resolve(
            isRegularWidth: true,
            width: 916,
            height: 669,
            leadingInset: 0,
            trailingInset: 84,
            isRightToLeft: false,
            division: CGRect(x: 480, y: 0, width: 40, height: 669)
        ))
        XCTAssertEqual(layout.leadingWidth, 480, accuracy: 0.01)
        XCTAssertEqual(layout.gapWidth, 40, accuracy: 0.01)
        XCTAssertEqual(layout.trailingWidth, 396, accuracy: 0.01)
    }

    func test_verticalDivisionMatchesFallbackInRTLWithAsymmetricStatusBar() throws {
        // Same physical 1000pt window with 84pt status column on physical right:
        // In RTL, layout-leading is physical right (leadingInset = 84, trailingInset = 0),
        // and physical division is still [480, 520] inside 916pt content.
        // Leading (physical right) column must get 396pt and trailing (physical left)
        // must get 480pt so the gap stays aligned on the physical hinge!
        let fromDivision = try XCTUnwrap(ContentSplitLayout.resolve(
            isRegularWidth: true,
            width: 916,
            height: 669,
            leadingInset: 84,
            trailingInset: 0,
            isRightToLeft: true,
            division: CGRect(x: 480, y: 0, width: 40, height: 669)
        ))
        let fromFallback = try XCTUnwrap(ContentSplitLayout.resolve(
            isRegularWidth: true,
            width: 916,
            height: 669,
            leadingInset: 84,
            trailingInset: 0,
            isRightToLeft: true,
            division: nil
        ))
        XCTAssertEqual(fromDivision.leadingWidth, 396, accuracy: 0.01)
        XCTAssertEqual(fromDivision.gapWidth, 40, accuracy: 0.01)
        XCTAssertEqual(fromDivision.trailingWidth, 480, accuracy: 0.01)
        XCTAssertEqual(fromDivision.leadingWidth, fromFallback.leadingWidth, accuracy: 0.01)
        XCTAssertEqual(fromDivision.trailingWidth, fromFallback.trailingWidth, accuracy: 0.01)
    }

    func test_horizontalDivisionRejectsBookSplit() {
        let layout = ContentSplitLayout.resolve(
            isRegularWidth: true,
            width: 951,
            height: 669,
            leadingInset: 0,
            trailingInset: 0,
            division: CGRect(x: 0, y: 314.5, width: 951, height: 40)
        )
        XCTAssertNil(layout)
    }

    func test_fallbackRejectsPortraitAspectRatio() {
        // Tall portrait canvas must not split side by side before division arrives.
        let layout = ContentSplitLayout.resolve(
            isRegularWidth: true,
            width: 760,
            height: 980,
            leadingInset: 0,
            trailingInset: 0,
            division: nil
        )
        XCTAssertNil(layout)
    }

    func test_zeroOrNegativeHeightNeverSplits() {
        let verticalDivision = CGRect(x: 455.5, y: 0, width: 40, height: 669)
        XCTAssertNil(ContentSplitLayout.resolve(
            isRegularWidth: true,
            width: 951,
            height: 0,
            leadingInset: 0,
            trailingInset: 0,
            division: nil
        ))
        XCTAssertNil(ContentSplitLayout.resolve(
            isRegularWidth: true,
            width: 951,
            height: -10,
            leadingInset: 0,
            trailingInset: 0,
            division: nil
        ))
        XCTAssertNil(ContentSplitLayout.resolve(
            isRegularWidth: true,
            width: 951,
            height: 0,
            leadingInset: 0,
            trailingInset: 0,
            division: verticalDivision
        ))
    }

    func test_narrowRegularWidthRejectsColumnsBelowMinimum() {
        let layout = ContentSplitLayout.resolve(
            isRegularWidth: true,
            width: 700,
            height: 600,
            leadingInset: 0,
            trailingInset: 0,
            division: nil
        )
        XCTAssertNil(layout)
    }

    func test_flexLayoutResolvesActiveHorizontalFold() throws {
        let flex = try XCTUnwrap(ContentFlexLayout.resolve(
            height: 951,
            division: CGRect(x: 0, y: 455.5, width: 669, height: 40)
        ))
        XCTAssertEqual(flex.topHeight, 455.5, accuracy: 0.01)
        XCTAssertEqual(flex.gapHeight, 40, accuracy: 0.01)
        XCTAssertEqual(flex.bottomHeight, 455.5, accuracy: 0.01)
    }

    func test_flexLayoutRejectsVerticalFoldAndNilDivision() {
        XCTAssertNil(ContentFlexLayout.resolve(height: 951, division: nil))
        XCTAssertNil(ContentFlexLayout.resolve(
            height: 669,
            division: CGRect(x: 455.5, y: 0, width: 40, height: 669)
        ))
    }

    func test_flexLayoutRejectsInsufficientHalfHeight() {
        XCTAssertNil(ContentFlexLayout.resolve(
            height: 360,
            division: CGRect(x: 0, y: 160, width: 669, height: 40)
        ))
    }

    func test_desktopSplitCollapsesForCompactWindowWidth() {
        XCTAssertNil(ContentSplitLayout.resolveDesktop(width: 600, height: 500))
        XCTAssertNil(ContentSplitLayout.resolveDesktop(width: 691, height: 680))
        XCTAssertNil(ContentSplitLayout.resolveDesktop(width: 960, height: 0))
    }

    func test_desktopSplitResolvesBalancedColumnsForDefaultDesktopWindow() throws {
        let layout = try XCTUnwrap(ContentSplitLayout.resolveDesktop(width: 960, height: 680))
        XCTAssertEqual(layout.gapWidth, ContentSplitLayout.desktopGapWidth, accuracy: 0.01)
        XCTAssertEqual(layout.leadingWidth, 384, accuracy: 0.01)
        XCTAssertEqual(layout.trailingWidth, 564, accuracy: 0.01)
        XCTAssertEqual(layout.leadingWidth + layout.gapWidth + layout.trailingWidth, 960, accuracy: 0.01)
    }

    func test_desktopSplitCapsLeadingColumnOnUltrawideWindow() throws {
        let layout = try XCTUnwrap(ContentSplitLayout.resolveDesktop(width: 1600, height: 900))
        XCTAssertEqual(layout.leadingWidth, ContentSplitLayout.maximumDesktopLeadingWidth, accuracy: 0.01)
        XCTAssertEqual(layout.trailingWidth, 1600 - ContentSplitLayout.maximumDesktopLeadingWidth - ContentSplitLayout.desktopGapWidth, accuracy: 0.01)
        XCTAssertEqual(layout.leadingWidth + layout.gapWidth + layout.trailingWidth, 1600, accuracy: 0.01)
    }
}
