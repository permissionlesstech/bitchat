//
// UnifiedChrome.swift
// bitchat
//
// Shared layout primitives so every root tab (Chats, Nearby, Places) and every
// modal sheet (Settings, Add Friend, New Group, Group Info, People, Notices)
// speaks one consistent visual language in both Liquid Glass and Matrix themes.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

/// Standard height and icon metrics shared across all top bars and rows.
enum ChromeMetrics {
    static let barHeight: CGFloat = 46
    static let iconSize: CGFloat = 16
    static let iconTapSize: CGFloat = 36
    /// Icon boxes in the bars do not grow with the text size. A larger icon
    /// would cover the next control.
    static let maxIconTypeSize: DynamicTypeSize = .xxxLarge
    static let backChevronSize: CGFloat = 15
    static let rowChevronSize: CGFloat = 12
    #if os(iOS)
    static let sheetHeaderHorizontalPadding: CGFloat = 20
    static let sheetHeaderTopPadding: CGFloat = 18
    static let sheetHeaderBottomPadding: CGFloat = 8
    #else
    static let sheetHeaderHorizontalPadding: CGFloat = 18
    static let sheetHeaderTopPadding: CGFloat = 14
    static let sheetHeaderBottomPadding: CGFloat = 6
    #endif
}

/// Descriptor for one destination in the top-left section dropdown menu.
struct SectionNavItem<Tab: Hashable>: Identifiable {
    let tab: Tab
    let title: String
    let systemImage: String
    var badgeCount: Int = 0
    /// True only for actionable unread indicators (e.g. unread DMs in Chats),
    /// never for passive presence counts like nearby BLE peers.
    var showsAlertDot: Bool = false
    var accessibilityID: String?

    var id: Tab { tab }
}

extension EnvironmentValues {
    /// True on wide book-mode layouts (e.g. iPhone Duo inner display) where
    /// root tabs switch in one tap via a compact pill instead of a dropdown.
    @Entry var usesWideNavStrip = false
}

/// Top-left section switcher inside `AppTopBar`, maximizing vertical space with
/// zero bottom chrome. Renders a 1-tap 4-icon strip on wide Duo displays and a
/// compact dropdown elsewhere.
struct SectionNavMenu<Tab: Hashable>: View {
    let currentTab: Tab
    let items: [SectionNavItem<Tab>]
    let onSelect: (Tab) -> Void

    @Environment(\.usesWideNavStrip) private var usesWideNavStrip
    @Environment(\.appTheme) private var theme
    @ThemedPalette private var palette

    private var currentTitle: String {
        items.first(where: { $0.tab == currentTab })?.title ?? ""
    }

    private var hasUnreadElsewhere: Bool {
        items.contains { $0.tab != currentTab && $0.showsAlertDot }
    }

    var body: some View {
        if usesWideNavStrip {
            ViewThatFits(in: .horizontal) {
                wideNavStrip(showsSelectedTitle: true)
                    .fixedSize(horizontal: true, vertical: false)
                wideNavStrip(showsSelectedTitle: false)
                    .fixedSize(horizontal: true, vertical: false)
                compactDropdown
            }
        } else {
            compactDropdown
        }
    }

    private func wideNavStrip(showsSelectedTitle: Bool) -> some View {
        HStack(spacing: 4) {
            ForEach(items) { item in
                let isSelected = item.tab == currentTab
                Button {
                    onSelect(item.tab)
                } label: {
                    HStack(spacing: 5) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: item.systemImage)
                                .font(.bitchatSystem(size: 14, weight: isSelected ? .semibold : .medium))
                                .foregroundColor(isSelected ? palette.accentForeground : palette.secondary)

                            if item.showsAlertDot && !isSelected {
                                Circle()
                                    .fill(palette.alertRed)
                                    .frame(width: 6, height: 6)
                                    .offset(x: 3, y: -2)
                            }
                        }

                        if isSelected && showsSelectedTitle {
                            Text(item.title)
                                .bitchatFont(size: 13, weight: .semibold)
                                .foregroundColor(palette.accentForeground)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, isSelected ? 10 : 8)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill(isSelected ? palette.accent : Color.clear)
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title)
                .accessibilityValue(item.showsAlertDot && !isSelected ? String(localized: "content.accessibility.unread", defaultValue: "Unread", comment: "Accessibility value announcing unread activity on a navigation tab") : "")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier(item.accessibilityID ?? "bitchat.nav.tab.\(item.title.lowercased())")
            }
        }
        .padding(3)
        .background(
            Capsule()
                .fill(palette.cardBackground)
                .overlay(
                    Capsule()
                        .stroke(theme.usesGlassChrome ? palette.cardBorder.opacity(0.6) : palette.cardBorder, lineWidth: 0.75)
                )
        )
    }

    private var compactDropdown: some View {
        Menu {
            ForEach(items) { item in
                Button {
                    onSelect(item.tab)
                } label: {
                    if item.badgeCount > 0 {
                        Label {
                            Text(verbatim: "\(item.title) (\(item.badgeCount))")
                        } icon: {
                            Image(systemName: item.tab == currentTab ? "checkmark" : item.systemImage)
                        }
                    } else {
                        Label(
                            item.title,
                            systemImage: item.tab == currentTab ? "checkmark" : item.systemImage
                        )
                    }
                }
                .accessibilityIdentifier(item.accessibilityID ?? "bitchat.nav.tab.\(item.title.lowercased())")
            }
        } label: {
            HStack(spacing: 6) {
                Text(currentTitle)
                    .bitchatFont(size: 19, weight: .bold)
                    .foregroundColor(palette.primary)
                    .lineLimit(1)

                Image(systemName: "chevron.down")
                    .font(.bitchatSystem(size: ChromeMetrics.rowChevronSize, weight: .semibold))
                    .dynamicTypeSize(...ChromeMetrics.maxIconTypeSize)
                    .foregroundColor(palette.secondary)

                if hasUnreadElsewhere {
                    Circle()
                        .fill(palette.alertRed)
                        .frame(width: 7, height: 7)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .accessibilityLabel(currentTitle)
        .accessibilityValue(hasUnreadElsewhere ? String(localized: "content.accessibility.unread", defaultValue: "Unread", comment: "Accessibility value announcing unread activity on another tab") : "")
        .accessibilityIdentifier("bitchat.nav.menu")
    }
}

/// Fixed-width, monospaced-digit peer count pill so live BLE / geohash peer
/// fluctuations never shift adjacent controls in the top bar.
struct StablePeerCountPill: View {
    let icon: String
    let count: Int
    let tint: Color

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.bitchatSystem(size: 12, weight: .semibold))
                // The 14 pt box fits the icon only up to the default size.
                .dynamicTypeSize(...DynamicTypeSize.large)
                .frame(width: 14, alignment: .center)
            Text(count, format: .number)
                .bitchatFont(size: 12, weight: .semibold)
                .monospacedDigit()
                .frame(minWidth: 20, alignment: .center)
        }
        .foregroundColor(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(minWidth: 52)
        .background(tint.opacity(0.14))
        .clipShape(Capsule())
        .fixedSize(horizontal: true, vertical: false)
        .transaction { tx in
            // Prevent horizontal spring jitter when peer count ticks rapidly.
            tx.animation = nil
        }
    }
}

/// Surface style for `AppTopBar`. Root tabs float as Liquid Glass pills with
/// zero divider lines; sheets sit flush inside native rounded sheet corners.
enum AppTopBarStyle {
    case floating
    case sheet
}

/// Unified single top navigation bar used across root tabs, active Place rooms,
/// and DM/group sheets.
struct AppTopBar<Leading: View, Trailing: View>: View {
    @Environment(\.topCornerClearance) private var cornerClearance
    @Environment(\.appTheme) private var theme
    @ScaledMetric(relativeTo: .body) private var barHeight: CGFloat = ChromeMetrics.barHeight

    let style: AppTopBarStyle
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    init(
        style: AppTopBarStyle = .floating,
        @ViewBuilder leading: @escaping () -> Leading,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.style = style
        self.leading = leading
        self.trailing = trailing
    }

    var body: some View {
        let bar = HStack(spacing: 8) {
            leading()
                .layoutPriority(1)
            Spacer(minLength: 4)
            HStack(spacing: 2) {
                trailing()
            }
            .layoutPriority(3)
        }
        .frame(height: barHeight)

        switch style {
        case .floating:
            // Floating glass bars sit 10pt inside the screen edge plus 14pt
            // inner padding (24pt total); Matrix bars sit flush with 14pt inner
            // padding. Evaluate circular-corner intrusion at the bar's actual
            // vertical content offset (~11pt glass / ~9pt Matrix) instead of
            // y = 0 so curved zero-top-inset displays like iPhone Duo do not
            // strip 31pt of dead space from the bar while still clearing the bezel.
            let outerLeading: CGFloat = (theme.usesGlassChrome && cornerClearance.leading > 40) ? 8 : 0
            let outerTrailing: CGFloat = (theme.usesGlassChrome && cornerClearance.trailing > 40) ? 8 : 0
            let baseLeadingInset: CGFloat = theme.usesGlassChrome ? (24 + outerLeading) : 14
            let baseTrailingInset: CGFloat = theme.usesGlassChrome ? (24 + outerTrailing) : 14
            let contentOffsetY: CGFloat = theme.usesGlassChrome ? 11 : 9
            let extraLeading = TopCornerClearance.contentPadding(
                forCornerRadius: cornerClearance.leading,
                contentTopOffset: contentOffsetY,
                baseInset: baseLeadingInset
            )
            let extraTrailing = TopCornerClearance.contentPadding(
                forCornerRadius: cornerClearance.trailing,
                contentTopOffset: contentOffsetY,
                baseInset: baseTrailingInset
            )
            bar
                .padding(.leading, 14 + extraLeading)
                .padding(.trailing, 14 + extraTrailing)
                .themedChromePanel(edge: .top)
                .padding(.leading, outerLeading)
                .padding(.trailing, outerTrailing)
        case .sheet:
            bar
                .padding(.horizontal, ChromeMetrics.sheetHeaderHorizontalPadding)
                .padding(.top, ChromeMetrics.sheetHeaderTopPadding)
                .padding(.bottom, ChromeMetrics.sheetHeaderBottomPadding)
                .themedSurface()
        }
    }
}

extension View {
    /// Arms the Stealth Mode emergency triple-tap panic wipe on root top bars.
    /// Uses `simultaneousGesture` so single-tap navigation menus and buttons keep
    /// responding immediately while a deliberate triple-tap triggers the dialog.
    func stealthTripleTapPanicWipe(action: @escaping () -> Void) -> some View {
        self.simultaneousGesture(
            TapGesture(count: 3)
                .onEnded {
                    guard PrivacyModeSettings.isTripleTapPanicEnabled() else { return }
                    action()
                }
        )
    }
}

/// Consistent icon button for `AppTopBar` and sheet toolbars (36×36 visual
/// box with 44pt effective hit area).
struct TopBarIconButton: View {
    let systemImage: String
    let accessibilityLabel: String
    var color: Color? = nil
    var badgeCount: Int = 0
    let action: () -> Void

    @ThemedPalette private var palette

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: systemImage)
                    .font(.bitchatSystem(size: ChromeMetrics.iconSize, weight: .medium))
                    .dynamicTypeSize(...ChromeMetrics.maxIconTypeSize)
                    .foregroundColor(color ?? palette.primary)
                    .frame(width: ChromeMetrics.iconTapSize, height: ChromeMetrics.iconTapSize)
                    .contentShape(Rectangle().inset(by: -4))

                if badgeCount > 0 {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 7, height: 7)
                        .offset(x: -5, y: 6)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(badgeCount > 0 ? "\(badgeCount)" : "")
    }
}

/// Unified sheet header: flush with native rounded sheet corners and borderless
/// so there are zero double-rounded corner collisions or heavy divider lines.
struct ThemedSheetHeader<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder let trailing: () -> Trailing
    let onClose: () -> Void

    @ThemedPalette private var palette
    @ScaledMetric(relativeTo: .body) private var barHeight: CGFloat = ChromeMetrics.barHeight

    init(
        title: String,
        subtitle: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() },
        onClose: @escaping () -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing
        self.onClose = onClose
    }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .bitchatFont(size: 18, weight: .semibold)
                    .foregroundColor(palette.primary)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .bitchatFont(size: 12)
                        .foregroundColor(palette.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            trailing()
            SheetCloseButton(action: onClose)
                .foregroundColor(palette.primary)
        }
        .frame(minHeight: barHeight)
        .padding(.horizontal, ChromeMetrics.sheetHeaderHorizontalPadding)
        .padding(.top, ChromeMetrics.sheetHeaderTopPadding)
        .padding(.bottom, ChromeMetrics.sheetHeaderBottomPadding)
        .themedSurface()
    }
}

/// Unified grouped card container used across Settings, Places, Groups, and Add Friend.
struct ThemedCard<Content: View>: View {
    let padding: CGFloat
    let spacing: CGFloat
    let content: Content

    @ThemedPalette private var palette

    init(
        padding: CGFloat = 14,
        spacing: CGFloat = 10,
        @ViewBuilder content: () -> Content
    ) {
        self.padding = padding
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            content
        }
        .padding(padding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                .stroke(palette.cardBorder, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous))
    }
}

/// Frameless compact top header used on iPhone Duo when root navigation and
/// tab actions live in the system vertical bar column — reclaiming vertical
/// screen height and removing redundant floating bar chrome (matching native
/// Duo apps like Messages, Files, and Contacts).
struct CompactRailTitleHeader: View {
    let title: String
    var subtitle: String? = nil
    var titleSize: CGFloat = 22

    @Environment(\.topCornerClearance) private var cornerClearance
    @ThemedPalette private var palette

    var body: some View {
        let extraLeading = TopCornerClearance.contentPadding(
            forCornerRadius: cornerClearance.leading,
            contentTopOffset: 14,
            baseInset: 12
        )
        let extraTrailing = TopCornerClearance.contentPadding(
            forCornerRadius: cornerClearance.trailing,
            contentTopOffset: 14,
            baseInset: 12
        )
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .bitchatFont(size: titleSize, weight: .bold)
                .foregroundColor(palette.primary)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)

            if let subtitle, !subtitle.isEmpty {
                Text(verbatim: subtitle)
                    .bitchatFont(size: 12, weight: .medium)
                    .foregroundColor(palette.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)
        }
        .padding(.leading, 16 + extraLeading)
        .padding(.trailing, 16 + extraTrailing)
        .padding(.top, 10)
        .padding(.bottom, 4)
        .zIndex(1)
    }
}

extension View {
    /// Suppresses iOS 26+ automatic top scroll-edge blur when a frameless
    /// `CompactRailTitleHeader` sits directly above a scroll container.
    @ViewBuilder
    func hideTopScrollEdgeEffect() -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            scrollEdgeEffectHidden(true, for: .top)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

/// Unified uppercase section caption placed above `ThemedCard` blocks.
struct ThemedSectionLabel: View {
    let text: String
    @ThemedPalette private var palette

    var body: some View {
        Text(text)
            .bitchatFont(size: 11, weight: .semibold)
            .foregroundColor(palette.secondary)
            .tracking(0.4)
            .accessibilityAddTraits(.isHeader)
    }
}
