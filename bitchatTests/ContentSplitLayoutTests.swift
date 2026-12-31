//
// ContentSplitLayoutTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CoreGraphics
import SwiftUI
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

    func test_iPadPortraitSmallAndMediumStaySingleColumnWhile13InchSplits() throws {
        // Portrait iPad mini (744pt), iPad Air / A16 (820pt), and 11" iPad Pro
        // (834pt) stay single-column so neither pane shrinks narrower than an
        // iPhone or crushes top-bar controls.
        for width: CGFloat in [744, 820, 834] {
            XCTAssertNil(ContentSplitLayout.resolve(
                isRegularWidth: true,
                width: width,
                height: 1194,
                leadingInset: 0,
                trailingInset: 0,
                isPad: true,
                division: nil
            ))
        }

        // 13" iPad Pro portrait (1024x1366) splits cleanly with spacious columns.
        let thirteenInch = try XCTUnwrap(ContentSplitLayout.resolve(
            isRegularWidth: true,
            width: 1024,
            height: 1366,
            leadingInset: 0,
            trailingInset: 0,
            isPad: true,
            division: nil
        ))
        XCTAssertEqual(thirteenInch.gapWidth, ContentSplitLayout.desktopGapWidth, accuracy: 0.01)
        XCTAssertEqual(thirteenInch.leadingWidth, ContentSplitLayout.minimumPadLeadingWidth, accuracy: 0.01)
        XCTAssertEqual(thirteenInch.trailingWidth, 1024 - ContentSplitLayout.minimumPadLeadingWidth - ContentSplitLayout.desktopGapWidth, accuracy: 0.01)
    }

    func test_iPadLandscapeRegularWidthCapsLeadingColumnWithoutHingeGap() throws {
        // iPad mini landscape (1133x744): 40% leading = 453pt with 12pt gap.
        let mini = try XCTUnwrap(ContentSplitLayout.resolve(
            isRegularWidth: true,
            width: 1133,
            height: 744,
            leadingInset: 0,
            trailingInset: 0,
            isPad: true,
            division: nil
        ))
        XCTAssertEqual(mini.gapWidth, ContentSplitLayout.desktopGapWidth, accuracy: 0.01)
        XCTAssertEqual(mini.leadingWidth, 453, accuracy: 0.01)
        XCTAssertEqual(mini.trailingWidth, 1133 - 453 - ContentSplitLayout.desktopGapWidth, accuracy: 0.01)

        // 13" iPad Pro landscape (1366x1024) caps leading at maximumPadLeadingWidth (460pt).
        let pro13 = try XCTUnwrap(ContentSplitLayout.resolve(
            isRegularWidth: true,
            width: 1366,
            height: 1024,
            leadingInset: 0,
            trailingInset: 0,
            isPad: true,
            division: nil
        ))
        XCTAssertEqual(pro13.gapWidth, ContentSplitLayout.desktopGapWidth, accuracy: 0.01)
        XCTAssertEqual(pro13.leadingWidth, ContentSplitLayout.maximumPadLeadingWidth, accuracy: 0.01)
        XCTAssertEqual(pro13.trailingWidth, 1366 - ContentSplitLayout.maximumPadLeadingWidth - ContentSplitLayout.desktopGapWidth, accuracy: 0.01)
    }

    func test_iPadCompactSlideOverAndNarrowSplitViewCollapseToSingleColumn() {
        // Slide Over (compact width) never splits.
        XCTAssertNil(ContentSplitLayout.resolve(
            isRegularWidth: false,
            width: 320,
            height: 1024,
            leadingInset: 0,
            trailingInset: 0,
            isPad: true,
            division: nil
        ))
        // Narrow Split View below minimumPadSplitWidth (900pt) collapses.
        XCTAssertNil(ContentSplitLayout.resolve(
            isRegularWidth: true,
            width: 678,
            height: 1024,
            leadingInset: 0,
            trailingInset: 0,
            isPad: true,
            division: nil
        ))
    }

    #if os(iOS)
    func test_verticalRailResolvesDuoTrailingColumnMetrics() throws {
        // Folded Duo outer display (466x678): 382pt safe content + 84pt trailing bar.
        let rail = try XCTUnwrap(DuoVerticalRailLayout.resolve(
            preferredEdge: .trailing,
            safeArea: EdgeInsets(top: 0, leading: 0, bottom: 20, trailing: 84),
            containerWidth: 382,
            isRightToLeft: false,
            occlusions: [],
            statusCornerHeight: 124
        ))
        XCTAssertEqual(rail.edge, .trailing)
        XCTAssertEqual(rail.width, 84, accuracy: 0.01)
        XCTAssertEqual(rail.outerPadding, 24, accuracy: 0.01)
        XCTAssertEqual(rail.innerPadding, 12, accuracy: 0.01)
        XCTAssertEqual(rail.leadingPadding, 12, accuracy: 0.01)
        XCTAssertEqual(rail.trailingPadding, 24, accuracy: 0.01)
        XCTAssertEqual(rail.bottomPadding, 24, accuracy: 0.01)
        XCTAssertEqual(rail.topClearance, 174, accuracy: 0.01)
        XCTAssertEqual(rail.ignoredSafeAreaEdges, [.top, .bottom, .trailing])
    }

    func test_verticalRailMirrorsPaddingOnLeadingEdge() throws {
        let rail = try XCTUnwrap(DuoVerticalRailLayout.resolve(
            preferredEdge: .leading,
            safeArea: EdgeInsets(top: 0, leading: 84, bottom: 34, trailing: 0),
            containerWidth: 867,
            isRightToLeft: true
        ))
        XCTAssertEqual(rail.edge, .leading)
        XCTAssertEqual(rail.leadingPadding, 24, accuracy: 0.01)
        XCTAssertEqual(rail.trailingPadding, 12, accuracy: 0.01)
        XCTAssertEqual(rail.bottomPadding, 24, accuracy: 0.01)
        XCTAssertEqual(rail.ignoredSafeAreaEdges, [.top, .bottom, .leading])
    }

    func test_verticalRailClearsRailOcclusionAndIgnoresOppositeSideOcclusion() throws {
        let railOcclusion = CGRect(x: 394, y: 12, width: 48, height: 184) // maxY = 196 on physical right
        let oppositeOcclusion = CGRect(x: 8, y: 0, width: 40, height: 240) // physical left — must not push right rail

        let rail = try XCTUnwrap(DuoVerticalRailLayout.resolve(
            preferredEdge: .trailing,
            safeArea: EdgeInsets(top: 0, leading: 0, bottom: 20, trailing: 84),
            containerWidth: 382,
            isRightToLeft: false,
            occlusions: [railOcclusion, oppositeOcclusion]
        ))
        XCTAssertEqual(rail.topClearance, 196, accuracy: 0.01)
    }

    func test_verticalRailReturnsNilWithoutSystemVerticalBar() {
        XCTAssertNil(DuoVerticalRailLayout.resolve(
            preferredEdge: nil,
            safeArea: EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 0),
            containerWidth: 393
        ))
        XCTAssertNil(DuoVerticalRailLayout.resolve(
            preferredEdge: .trailing,
            safeArea: EdgeInsets(top: 0, leading: 0, bottom: 20, trailing: 24),
            containerWidth: 393
        ))
    }

    func test_verticalRailTabVisibilityPreventsCapsuleOverflowAcrossHeights() {
        XCTAssertEqual(DuoVerticalRailLayout.capsuleHeight(itemCount: 4), 174, accuracy: 0.01)
        XCTAssertEqual(DuoVerticalRailLayout.minimumHeightForTabs, 240, accuracy: 0.01)

        // With actions present, 220..<240pt cannot fit 56pt actions + 10pt gap + 174pt 4-tab capsule.
        XCTAssertFalse(DuoVerticalRailLayout.showsTabSwitcher(availableHeight: 220, tabCount: 4, hasActions: true))
        XCTAssertFalse(DuoVerticalRailLayout.showsTabSwitcher(availableHeight: 239, tabCount: 4, hasActions: true))
        XCTAssertTrue(DuoVerticalRailLayout.showsTabSwitcher(availableHeight: 240, tabCount: 4, hasActions: true))

        // Without actions (e.g. split Settings tab), the 174pt 4-tab capsule fits without action reserve.
        XCTAssertFalse(DuoVerticalRailLayout.showsTabSwitcher(availableHeight: 173, tabCount: 4, hasActions: false))
        XCTAssertTrue(DuoVerticalRailLayout.showsTabSwitcher(availableHeight: 174, tabCount: 4, hasActions: false))

        let tabHeight = DuoVerticalRailLayout.capsuleHeight(itemCount: 4)
        for hasActions in [false, true] {
            for height in stride(from: CGFloat(0), through: 500, by: 1) {
                let showsTabs = DuoVerticalRailLayout.showsTabSwitcher(
                    availableHeight: height,
                    tabCount: 4,
                    hasActions: hasActions
                )
                let showsActions = hasActions && height >= DuoVerticalRailLayout.minimumActionsCapsuleHeight
                let actionsMax = DuoVerticalRailLayout.actionsMaxHeight(
                    availableHeight: height,
                    tabCount: 4,
                    showsTabs: showsTabs
                )
                let gap: CGFloat = (showsActions && showsTabs) ? DuoVerticalRailLayout.minimumCapsuleGap : 0
                let totalRequired = (showsActions ? actionsMax : 0) + gap + (showsTabs ? tabHeight : 0)
                XCTAssertLessThanOrEqual(
                    totalRequired,
                    height + 0.01,
                    "Rail overflowed availableHeight=\(height) (hasActions=\(hasActions), required=\(totalRequired))"
                )
            }
        }
    }

    @MainActor
    func test_verticalRailToggleItemsKeepStableIdentityWithSelectedState() {
        let palette = ThemePalette.liquidGlass(.light)
        let expectedFeedLabel = String(localized: "place_feed.mode.feed", defaultValue: "Feed", comment: "")
        let expectedInfoLabel = String(localized: "app_info.tab.info", defaultValue: "Info", comment: "")

        let exploreStateItem = ContentNavigationRail.placesModeActionItem(
            isFeedMode: false,
            palette: palette,
            action: {}
        )
        let feedStateItem = ContentNavigationRail.placesModeActionItem(
            isFeedMode: true,
            palette: palette,
            action: {}
        )
        XCTAssertEqual(exploreStateItem.id, "places.mode")
        XCTAssertEqual(exploreStateItem.accessibilityLabel, expectedFeedLabel)
        XCTAssertEqual(exploreStateItem.systemImage, "rectangle.stack")
        XCTAssertFalse(exploreStateItem.isSelected)

        XCTAssertEqual(feedStateItem.id, "places.mode")
        XCTAssertEqual(feedStateItem.accessibilityLabel, expectedFeedLabel)
        XCTAssertEqual(feedStateItem.systemImage, "rectangle.stack.fill")
        XCTAssertTrue(feedStateItem.isSelected)

        let settingsStateItem = ContentNavigationRail.settingsPaneActionItem(
            showingInfo: false,
            palette: palette,
            action: {}
        )
        let infoStateItem = ContentNavigationRail.settingsPaneActionItem(
            showingInfo: true,
            palette: palette,
            action: {}
        )
        XCTAssertEqual(settingsStateItem.id, "settings.pane")
        XCTAssertEqual(settingsStateItem.accessibilityLabel, expectedInfoLabel)
        XCTAssertEqual(settingsStateItem.systemImage, "info.circle")
        XCTAssertFalse(settingsStateItem.isSelected)

        XCTAssertEqual(infoStateItem.id, "settings.pane")
        XCTAssertEqual(infoStateItem.accessibilityLabel, expectedInfoLabel)
        XCTAssertEqual(infoStateItem.systemImage, "info.circle.fill")
        XCTAssertTrue(infoStateItem.isSelected)
    }

    @MainActor
    func test_verticalRailNearbyPeopleActionPopulatesAccessibilityValue() {
        let palette = ThemePalette.liquidGlass(.dark)

        let bridgedItem = ContentNavigationRail.nearbyPeopleActionItem(
            reachableMeshPeerCount: 2,
            bridgedPeerCount: 3,
            connectedMeshPeerCount: 1,
            isSelected: true,
            palette: palette,
            action: {}
        )
        XCTAssertEqual(bridgedItem.id, "nearby.people")
        XCTAssertEqual(bridgedItem.countLabel, 5)
        XCTAssertTrue(bridgedItem.isSelected)
        XCTAssertEqual(
            bridgedItem.accessibilityValue,
            String(
                format: String(localized: "content.accessibility.bridged_count", defaultValue: "%lld more people across the bridge", comment: ""),
                locale: .current,
                3
            )
        )

        let connectedValue = ContentNavigationRail.nearbyPeopleAccessibilityValue(
            bridgedPeerCount: 0,
            connectedMeshPeerCount: 2
        )
        XCTAssertEqual(
            connectedValue,
            String(localized: "content.accessibility.peers_connected", comment: "")
        )
        XCTAssertFalse(connectedValue.isEmpty)

        let disconnectedValue = ContentNavigationRail.nearbyPeopleAccessibilityValue(
            bridgedPeerCount: 0,
            connectedMeshPeerCount: 0
        )
        XCTAssertEqual(
            disconnectedValue,
            String(localized: "content.accessibility.peers_none", comment: "")
        )
        XCTAssertFalse(disconnectedValue.isEmpty)
        XCTAssertNotEqual(connectedValue, disconnectedValue)
    }
    #endif
}
