//
// QRCodeViews.swift
// bitchat
//

import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
import os
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Placeholder view to display the user's verification QR payload as text.
struct MyQRView: View {
    let qrString: String
    @Environment(\.colorScheme) var colorScheme
    @ThemedPalette private var palette
    // Palette-tinted so the box follows the theme (green under matrix)
    // instead of a fixed gray band over the glass gradient.
    private var boxColor: Color { palette.secondary.opacity(0.1) }

    private enum Strings {
        static let title = String(localized: "verification.my_qr.title")
        static let accessibilityLabel = String(localized: "verification.my_qr.accessibility_label", comment: "Accessibility label describing the verification QR code")
    }

    var body: some View {
        VStack(spacing: 12) {
            Text(Strings.title)
                .bitchatFont(size: 16, weight: .bold)

            VStack(spacing: 10) {
                QRCodeImage(data: qrString, size: 240)
                    .accessibilityLabel(Strings.accessibilityLabel)

                // Non-scrolling, fully visible URL (wraps across lines)
                Text(qrString)
                    .bitchatFont(size: 11)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .background(boxColor)
                    .cornerRadius(8)
            }
            .padding()
            .frame(maxWidth: .infinity)
            .background(boxColor)
            .cornerRadius(8)
        }
        .padding()
    }
}

/// Shares a single CoreImage `CIContext` and caches rendered QR `CGImage`s by
/// payload + scale so SwiftUI re-renders (e.g. copy-banner toggles) never rebuild
/// CoreImage pipelines on the main thread.
enum QRCodeImageCache {
    private struct CacheKey: Hashable, Sendable {
        let data: String
        let scale: Int

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.data == rhs.data && lhs.scale == rhs.scale
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(data)
            hasher.combine(scale)
        }
    }

    private struct CachedEntry: @unchecked Sendable {
        let image: CGImage
    }

    private struct CacheState: Sendable {
        var entries: [CacheKey: CachedEntry] = [:]
        var order: [CacheKey] = []
    }

    /// `CIContext` is thread-safe and intended to be reused across renders.
    private final class SharedCIContext: @unchecked Sendable {
        let value = CIContext(options: nil)
    }

    private static let maxEntries = 16
    private static let sharedContext = SharedCIContext()
    private static let cache = OSAllocatedUnfairLock(initialState: CacheState())

    static func image(for data: String, size: CGFloat) -> CGImage? {
        let scale = max(1, Int(size / 32))
        let key = CacheKey(data: data, scale: scale)

        if let cached = cache.withLock({ $0.entries[key]?.image }) {
            return cached
        }

        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(data.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let transformed = outputImage.transformed(
            by: CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale))
        )
        guard let cgImage = sharedContext.value.createCGImage(transformed, from: transformed.extent)
            ?? outputImage.cgImage else {
            return nil
        }

        cache.withLock { state in
            if state.entries[key] == nil {
                if state.order.count >= maxEntries, let evicted = state.order.first {
                    state.order.removeFirst()
                    state.entries.removeValue(forKey: evicted)
                }
                state.order.append(key)
            }
            state.entries[key] = CachedEntry(image: cgImage)
        }
        return cgImage
    }

    static func clearCache() {
        cache.withLock { state in
            state.entries.removeAll()
            state.order.removeAll()
        }
    }
}

// Render a QR code image for a given string using CoreImage
struct QRCodeImage: View {
    let data: String
    let size: CGFloat
    @ThemedPalette private var palette

    private enum Strings {
        static let unavailable = String(localized: "verification.my_qr.unavailable")
    }

    var body: some View {
        Group {
            if let image = QRCodeImageCache.image(for: data, size: size) {
                Image(decorative: image, scale: 1.0)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: size, height: size)
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(palette.secondary.opacity(0.5), lineWidth: 1)
                    .frame(width: size, height: size)
                    .overlay(
                        Text(Strings.unavailable)
                            .bitchatFont(size: 12)
                            .foregroundColor(palette.secondary)
                    )
            }
        }
    }
}
