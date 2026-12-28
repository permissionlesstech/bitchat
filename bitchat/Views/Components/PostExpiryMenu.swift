//
// PostExpiryMenu.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

/// Compact capsule dropdown for selecting post/notice expiration lifetime.
struct PostExpiryMenu: View {
    @Binding var selection: PostExpiry
    let allowsPermanent: Bool

    @ThemedPalette private var palette

    private var showsExpiringHighlight: Bool {
        allowsPermanent && !selection.isPermanent
    }

    private var accessibilityLabelText: String {
        let prefix = String(
            localized: "board.compose.expiry",
            defaultValue: "Expires in",
            comment: "Label for the board post expiry picker"
        )
        return "\(prefix): \(selection.accessibilityLabel)"
    }

    var body: some View {
        Menu {
            Section(
                String(
                    localized: "board.compose.expiry",
                    defaultValue: "Expires in",
                    comment: "Label for the board post expiry picker"
                )
            ) {
                ForEach(PostExpiry.options(allowsPermanent: allowsPermanent)) { option in
                    Button {
                        selection = option
                        PostExpiry.persistLastUsed(option, allowsPermanent: allowsPermanent)
                    } label: {
                        HStack {
                            Text(option.menuLabel)
                            if selection == option {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "clock")
                    .font(.bitchatSystem(size: 10, weight: .semibold))
                    .foregroundColor(showsExpiringHighlight ? palette.accent : palette.secondary)
                Text(verbatim: selection.shortLabel)
                    .bitchatFont(size: 11, weight: .semibold)
                    .foregroundColor(showsExpiringHighlight ? palette.accent : palette.secondary)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.bitchatSystem(size: 8, weight: .semibold))
                    .foregroundColor(showsExpiringHighlight ? palette.accent.opacity(0.8) : palette.secondary.opacity(0.75))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(showsExpiringHighlight ? palette.accent.opacity(0.14) : palette.cardBackground)
            .overlay(
                Capsule()
                    .stroke(showsExpiringHighlight ? palette.accent.opacity(0.38) : palette.cardBorder, lineWidth: 1)
            )
            .clipShape(Capsule())
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabelText)
    }
}
