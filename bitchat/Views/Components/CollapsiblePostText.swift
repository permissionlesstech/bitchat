//
// CollapsiblePostText.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

/// Text of a notice, place post or thread reply. Long text collapses behind
/// Show more by the same rule and to the same height as a chat message.
struct CollapsiblePostText: View {
    let content: String
    let fontSize: CGFloat

    @ThemedPalette private var palette
    @State private var isExpanded = false

    var body: some View {
        let isLong = content.isLongForDisplay()
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: content)
                .bitchatFont(size: fontSize)
                .foregroundColor(palette.primary)
                .fixedSize(horizontal: false, vertical: true)
                .lineLimit(isLong && !isExpanded ? TransportConfig.uiLongMessageLineLimit : nil)

            if isLong {
                Button(isExpanded
                    ? String(localized: "content.message.show_less")
                    : String(localized: "content.message.show_more")) {
                    isExpanded.toggle()
                }
                .buttonStyle(.plain)
                .bitchatFont(size: 12, weight: .semibold)
                .foregroundColor(palette.accentBlue)
            }
        }
    }
}
