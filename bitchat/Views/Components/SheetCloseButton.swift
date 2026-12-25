//
// SheetCloseButton.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

/// The close "X" every sheet and header shares. In `.sheet` style (default),
/// renders inside a circular Liquid Glass / tinted chrome button sized to sit
/// concentrically inside iOS 26's large sheet corner radius with a 44pt hit
/// target. In `.plain` style, renders a bare glyph for use inside an existing
/// floating glass bar.
struct SheetCloseButton: View {
    enum Style {
        case sheet
        case plain
    }

    let style: Style
    let action: () -> Void

    init(style: Style = .sheet, action: @escaping () -> Void) {
        self.style = style
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            switch style {
            case .sheet:
                Image(systemName: "xmark")
                    .font(.bitchatSystem(size: 14, weight: .semibold))
                    .dynamicTypeSize(...ChromeMetrics.maxIconTypeSize)
                    .frame(width: ChromeMetrics.iconTapSize, height: ChromeMetrics.iconTapSize)
                    .modifier(SheetCloseChromeModifier())
                    .contentShape(Circle().inset(by: -4))
            case .plain:
                Image(systemName: "xmark")
                    .font(.bitchatSystem(size: 15, weight: .semibold))
                    .dynamicTypeSize(...ChromeMetrics.maxIconTypeSize)
                    .frame(width: ChromeMetrics.iconTapSize, height: ChromeMetrics.iconTapSize)
                    .contentShape(Rectangle().inset(by: -4))
            }
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .accessibilityLabel(String(localized: "common.close", comment: "Accessibility label for close buttons"))
    }
}

private struct SheetCloseChromeModifier: ViewModifier {
    @Environment(\.appTheme) private var theme
    @ThemedPalette private var palette

    @ViewBuilder
    func body(content: Content) -> some View {
        if theme.usesGlassChrome {
            #if compiler(>=6.2)
            if #available(iOS 26.0, macOS 26.0, *) {
                content.glassEffect(.regular.interactive(), in: Circle())
            } else {
                materialFallback(content)
            }
            #else
            materialFallback(content)
            #endif
        } else {
            content
                .background(Circle().fill(palette.cardBackground))
                .overlay(Circle().stroke(palette.cardBorder, lineWidth: 1))
        }
    }

    private func materialFallback(_ content: Content) -> some View {
        content
            .background(Circle().fill(.ultraThinMaterial))
            .overlay(Circle().stroke(palette.cardBorder, lineWidth: 0.75))
    }
}
