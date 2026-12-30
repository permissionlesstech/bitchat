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
    /// Given by a row that hides its buttons from VoiceOver and offers this
    /// one as an action.
    var expansion: Binding<Bool>?

    @ThemedPalette private var palette
    @State private var ownExpansion = false

    static func buttonTitle(isExpanded: Bool) -> String {
        isExpanded
            ? String(localized: "content.message.show_less")
            : String(localized: "content.message.show_more")
    }

    var body: some View {
        let isLong = content.isLongForDisplay()
        let isExpanded = expansion ?? $ownExpansion
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: content)
                .bitchatFont(size: fontSize)
                .foregroundColor(palette.primary)
                .fixedSize(horizontal: false, vertical: true)
                .lineLimit(isLong && !isExpanded.wrappedValue ? TransportConfig.uiLongMessageLineLimit : nil)

            if isLong {
                Button(Self.buttonTitle(isExpanded: isExpanded.wrappedValue)) {
                    isExpanded.wrappedValue.toggle()
                }
                .buttonStyle(.plain)
                .bitchatFont(size: 12, weight: .semibold)
                .foregroundColor(palette.accentBlue)
            }
        }
    }
}
