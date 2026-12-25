import SwiftUI
import Testing
@testable import bitchat

/// Only a picture shows these faults: cut letters and unreadable text.
@Suite("ConnectivityStatusBanner rendering")
@MainActor
struct ConnectivityStatusBannerRenderingTests {
    /// Text that wraps makes the pill tall. The text box starts at (14, 7),
    /// and a tall capsule cuts that corner.
    ///
    /// Matrix only: `ImageRenderer` does not draw Liquid Glass. Both themes
    /// use the same shape.
    @Test
    func tallStatusPill_doesNotCutItsText() throws {
        let tall = Color.clear.frame(width: 120, height: 120)

        let pill = try RenderedPixels(tall.themedStatusPill().environment(\.appTheme, .matrix))
        #expect(pill.alpha(x: 14, y: 7) > 0)
        #expect(pill.alpha(x: 0, y: 0) == 0)

        // The vertical rail has no text and stays a capsule.
        let rail = try RenderedPixels(tall.themedVerticalRailCapsule().environment(\.appTheme, .matrix))
        #expect(rail.alpha(x: 14, y: 7) == 0)
    }

    /// WCAG AA asks for 4.5:1 at this text size. Red text on the red-tinted
    /// glass card does not reach it.
    @Test(arguments: ColorScheme.allCases)
    func glassAlert_textIsReadable(colorScheme: ColorScheme) throws {
        let image = try RenderedPixels(
            ConnectivityStatusBanner(issue: .torBlocked)
                .frame(width: 360)
                .background(AppTheme.liquidGlass.palette(for: colorScheme).background)
                .environment(\.appTheme, .liquidGlass)
                .environment(\.colorScheme, colorScheme)
        )
        let middle = image.height / 2

        let message = try image.contrast(x: 60..<200, y: (middle - 10)..<(middle + 10))
        #expect(message >= 4.5)
        let retry = try image.contrast(x: 296..<320, y: (middle - 4)..<(middle + 4))
        #expect(retry >= 4.5)
    }
}
