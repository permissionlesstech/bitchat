#if os(iOS)
import CoreGraphics
import SwiftUI
import Testing
@testable import bitchat

/// The boxes of top-bar icons do not grow with the text size. An icon that
/// outgrows its box covers the next control. macOS text styles do not scale,
/// so this runs on iOS only.
@Suite("Top bar icon size")
@MainActor
struct TopBarIconSizeTests {
    /// The box plus the 4 pt that each button adds around it for taps.
    private static let tapAreaSide = ChromeMetrics.iconTapSize + 8

    @Test(arguments: DynamicTypeSize.allCases)
    func barButtonIcon_staysInsideItsTapArea(size: DynamicTypeSize) throws {
        for symbol in ["person.3.fill", "person.badge.plus", "radio", "magnifyingglass", "pin", "qrcode"] {
            let icon = try paintedBox(
                of: TopBarIconButton(systemImage: symbol, accessibilityLabel: symbol, color: .black, action: {}),
                at: size
            )
            #expect(icon.width <= Self.tapAreaSide, "\(symbol) is \(icon.width) pt wide")
            #expect(icon.height <= Self.tapAreaSide, "\(symbol) is \(icon.height) pt high")
        }
    }

    @Test(arguments: DynamicTypeSize.allCases)
    func closeButtonIcon_staysInsideItsBox(size: DynamicTypeSize) throws {
        let icon = try paintedBox(of: SheetCloseButton(style: .plain, action: {}), at: size)
        #expect(icon.width <= ChromeMetrics.iconTapSize)
        #expect(icon.height <= ChromeMetrics.iconTapSize)
    }

    /// The icon is centered in a box that starts 8 pt from the pill edge, and
    /// the count starts 4 pt after that box. So an icon that comes closer than
    /// 4 pt to the edge also touches the count.
    @Test(arguments: DynamicTypeSize.allCases)
    func peerCountIcon_doesNotTouchTheCount(size: DynamicTypeSize) throws {
        for symbol in ["person.2.fill", "antenna.radiowaves.left.and.right"] {
            let view = StablePeerCountPill(icon: symbol, count: 12, tint: .black)
            let pill = try paintedBox(of: view, at: size)
            let content = try paintedBox(of: view, at: size, minimumAlpha: 128)
            #expect(content.minX - pill.minX >= 4, "\(symbol) starts \(content.minX - pill.minX) pt from the edge")
        }
    }

    /// Bounds, in points, of the pixels that are at least `minimumAlpha` opaque.
    private func paintedBox(of view: some View, at size: DynamicTypeSize, minimumAlpha: UInt8 = 26) throws -> CGRect {
        let side = 160
        let renderer = ImageRenderer(
            content: view
                .frame(width: CGFloat(side), height: CGFloat(side))
                .environment(\.dynamicTypeSize, size)
        )
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        var alpha = [UInt8](repeating: 0, count: side * side)
        let drawn = alpha.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: side,
                height: side,
                bitsPerComponent: 8,
                bytesPerRow: side,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
            ) else {
                return false
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        try #require(drawn)
        let painted = alpha.indices.filter { alpha[$0] >= minimumAlpha }
        let columns = painted.map { $0 % side }
        let rows = painted.map { $0 / side }
        let left = try #require(columns.min(), "The view must render")
        let right = try #require(columns.max())
        let top = try #require(rows.min())
        let bottom = try #require(rows.max())
        return CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
    }
}
#endif
