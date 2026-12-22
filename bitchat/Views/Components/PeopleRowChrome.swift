//
// PeopleRowChrome.swift
// bitchat
//
// Shared row, avatar, section header, lazy card, search bar, and empty state
// primitives for the People sheet across #mesh and location (#geohash) rooms.
// Matches UnifiedChrome / ChatsInboxView / PlacesTabView across Liquid Glass
// and Matrix themes while guaranteeing comfortable >= 44pt touch targets.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

/// Standard metrics shared by all rows inside the People sheet.
enum PeopleRowMetrics {
    static let avatarSize: CGFloat = 38
    static let rowHorizontalPadding: CGFloat = 14
    static let rowVerticalPadding: CGFloat = 10
    static let rowSpacing: CGFloat = 12
    /// Inset for hairline dividers so they align with the row's text column.
    static let dividerLeadingInset: CGFloat = rowHorizontalPadding + avatarSize + rowSpacing
    static let minRowHeight: CGFloat = 56
    /// Show the filter search bar once a roster reaches this many entries.
    static let searchBarThreshold: Int = 6
}

/// Optional corner presence dot displayed on `PeopleRowAvatar`.
enum PeoplePresenceDot: Equatable {
    case none
    case solid(Color)
    case ring(Color)
}

/// Circular tinted avatar matching `ChatsInboxView` & `ContactDetailSheet`,
/// with an optional live presence dot in the bottom-trailing corner.
struct PeopleRowAvatar: View {
    let label: String
    var systemImage: String? = nil
    let tint: Color
    var presence: PeoplePresenceDot = .none

    @ThemedPalette private var palette

    private var initial: String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "?" }
        return String(first).uppercased()
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ZStack {
                Circle()
                    .fill(tint.opacity(0.18))
                    .frame(width: PeopleRowMetrics.avatarSize, height: PeopleRowMetrics.avatarSize)

                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.bitchatSystem(size: 15, weight: .semibold))
                        .foregroundColor(tint)
                } else {
                    Text(verbatim: initial)
                        .bitchatFont(size: 16, weight: .bold)
                        .foregroundColor(tint)
                }
            }

            switch presence {
            case .none:
                EmptyView()
            case .solid(let color):
                Circle()
                    .fill(color)
                    .frame(width: 10, height: 10)
                    .overlay(
                        Circle()
                            .stroke(palette.cardBackground, lineWidth: 2)
                    )
                    .offset(x: 1, y: 1)
            case .ring(let color):
                Circle()
                    .fill(palette.cardBackground)
                    .frame(width: 10, height: 10)
                    .overlay(
                        Circle()
                            .stroke(color, lineWidth: 2)
                    )
                    .offset(x: 1, y: 1)
            }
        }
    }
}

/// Hairline divider aligned with the text column inside a People card.
struct PeopleRowDivider: View {
    @ThemedPalette private var palette

    var body: some View {
        Rectangle()
            .fill(palette.divider)
            .frame(height: 1)
            .padding(.leading, PeopleRowMetrics.dividerLeadingInset)
    }
}

/// Unified section header for the People sheet: uppercase label with a subtle
/// leading icon and optional trailing count capsule.
struct PeopleSectionHeader: View {
    @ThemedPalette private var palette
    let icon: String
    let iconColor: Color
    let title: String
    var count: Int? = nil

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.bitchatSystem(size: 11, weight: .semibold))
                .foregroundColor(iconColor)

            Text(verbatim: title.uppercased())
                .bitchatFont(size: 11, weight: .semibold)
                .foregroundColor(palette.secondary)
                .tracking(0.4)

            if let count {
                Text(verbatim: "\(count)")
                    .bitchatFont(size: 11, weight: .semibold)
                    .foregroundColor(palette.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(palette.cardBackground)
                    .overlay(
                        Capsule()
                            .stroke(palette.cardBorder, lineWidth: 1)
                    )
                    .clipShape(Capsule())
            }

            Spacer(minLength: 4)
        }
        .padding(.horizontal, 2)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Lazy variant of `ThemedCard` backed by `LazyVStack` so large geohash rooms
/// with hundreds of participants keep O(visible) row construction while sharing
/// the exact card styling of `ThemedCard`.
struct ThemedLazyCard<Content: View>: View {
    let content: Content

    @ThemedPalette private var palette

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                .stroke(palette.cardBorder, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous))
    }
}

/// Subtle inline pill badge (e.g. "You", "Blocked") used next to display names.
struct PeopleTagPill: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(verbatim: text)
            .bitchatFont(size: 10, weight: .semibold)
            .foregroundColor(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.14))
            .clipShape(Capsule())
    }
}

/// Unified empty state card used when no peers are around or a filter has no hits.
struct PeopleEmptyCard: View {
    let icon: String
    let tint: Color
    let title: String
    var subtitle: String? = nil

    @ThemedPalette private var palette

    var body: some View {
        ThemedCard {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.bitchatSystem(size: 18, weight: .semibold))
                    .foregroundColor(tint)
                    .frame(width: 40, height: 40)
                    .background(tint.opacity(0.14))
                    .clipShape(Circle())

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .bitchatFont(size: 15, weight: .semibold)
                        .foregroundColor(palette.primary)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .bitchatFont(size: 12)
                            .foregroundColor(palette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }
}

/// Compact search field matching `ChatsInboxView`'s search bar styling.
struct PeopleSearchBar: View {
    @Binding var query: String
    let placeholder: String

    @ThemedPalette private var palette

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.bitchatSystem(size: 13, weight: .medium))
                .foregroundColor(palette.secondary)

            TextField(placeholder, text: $query)
                .textFieldStyle(.plain)
                .bitchatFont(size: 14)
                .foregroundColor(palette.primary)
                .autocorrectionDisabled(true)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                #endif

            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.bitchatSystem(size: 14))
                        .foregroundColor(palette.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "common.clear", defaultValue: "Clear", comment: "Clear search query button"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(palette.cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous)
                .stroke(palette.cardBorder, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
    }
}
