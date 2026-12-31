//
// PlacesTabView.swift
// bitchat
//
// First-class Places tab using the unified AppTopBar and ThemedCard system:
// surfaces human-readable local location channels, quick join, bookmarks, and
// the 3D globe picker, switching cleanly into the selected place's room.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

private let placesGeohashCharset = Set("0123456789bcdefghjkmnpqrstuvwxyz")

enum PlacesTabSplitPolicy {
    static func showsModalGlobeButton(
        isSplitLayout: Bool,
        hasSplitLayout: Bool,
        hasActiveLocationChannel: Bool
    ) -> Bool {
        !((isSplitLayout || hasSplitLayout) && !hasActiveLocationChannel)
    }

    static func directoryBannerIssues(
        for mode: PlacesTabMode,
        panicWipeBlocked: Bool,
        torBlocked: Bool,
        torTransientStatus: TorTransientStatus?
    ) -> [ConnectivityIssue] {
        _ = mode
        var issues: [ConnectivityIssue] = []
        if panicWipeBlocked {
            issues.append(.panicWipeBlocked)
        }
        if let torIssue = ConnectivityIssue.resolveTorOnly(
            torBlocked: torBlocked,
            torTransientStatus: torTransientStatus
        ) {
            issues.append(torIssue)
        }
        return issues
    }

    static func directoryTopContentInset(
        usesVerticalChromeRail: Bool,
        usesGlassChrome: Bool,
        measuredTopChromeHeight: CGFloat?,
        fallbackTopInset: CGFloat
    ) -> CGFloat {
        guard !usesVerticalChromeRail, usesGlassChrome else { return 0 }
        return measuredTopChromeHeight ?? fallbackTopInset
    }
}

struct PlacesDirectoryBannersView: View {
    let mode: PlacesTabMode
    let panicWipeBlocked: Bool
    let torBlocked: Bool
    let torTransientStatus: TorTransientStatus?

    var body: some View {
        let issues = PlacesTabSplitPolicy.directoryBannerIssues(
            for: mode,
            panicWipeBlocked: panicWipeBlocked,
            torBlocked: torBlocked,
            torTransientStatus: torTransientStatus
        )
        let torIssue = issues.first { $0 != .panicWipeBlocked }
        VStack(spacing: 0) {
            if issues.contains(.panicWipeBlocked) {
                ConnectivityStatusBanner(issue: .panicWipeBlocked)
            }
            if let torIssue {
                ConnectivityStatusBanner(issue: torIssue)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: TransportConfig.uiAnimationMediumSeconds), value: torIssue)
    }
}

struct PlacesTabView<RoomContent: View, TrailingContent: View>: View {
    @Environment(AppChromeModel.self) private var appChromeModel
    @Environment(LocationChannelsModel.self) private var locationChannelsModel
    @Environment(PeerListModel.self) private var peerListModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.appTheme) private var theme
    @Environment(\.isSplitLayout) private var isSplitLayout
    @Environment(\.usesVerticalChromeRail) private var usesVerticalChromeRail
    @Environment(\.topCornerClearance) private var cornerClearance
    @ScaledMetric(relativeTo: .body) private var topBarHeight: CGFloat = ChromeMetrics.barHeight
    @ThemedPalette private var palette

    private var floatingTopInset: CGFloat { topBarHeight + 10 }

    private var showsModalGlobeButton: Bool {
        PlacesTabSplitPolicy.showsModalGlobeButton(
            isSplitLayout: isSplitLayout,
            hasSplitLayout: splitLayout != nil,
            hasActiveLocationChannel: activeLocationChannel != nil
        )
    }

    let navItems: [SectionNavItem<AppRootTab>]
    let onSelectTab: (AppRootTab) -> Void
    @Binding var activeLocationChannel: GeohashChannel?
    @Binding var activeLocationTitle: String?
    var splitLayout: ContentSplitLayout? = nil
    var externalTabMode: Binding<PlacesTabMode>? = nil
    var externalShowPublicProfileSheet: Binding<Bool>? = nil
    var externalShowGlobePicker: Binding<Bool>? = nil
    @ViewBuilder let roomContent: (GeohashChannel) -> RoomContent
    @ViewBuilder let townSquareTrailing: (GeohashChannel) -> TrailingContent

    @State private var customGeohash = ""
    @State private var customError: String?
    @State private var internalShowGlobePicker = false
    @State private var pickedGeohash: String?
    @State private var pendingShareGeohash: String?
    @State private var showSharePrecisionWarning = false
    @State private var activeSharePayload: ChannelSharePayload?
    @State private var internalTabMode: PlacesTabMode = .explore
    @State private var internalShowPublicProfileSheet = false
    @Environment(\.appViewServices) private var viewServices
    @State private var holdsLiveRefresh = false
    @State private var measuredDirectoryTopChromeHeight: CGFloat?

    private var profileStore: NostrProfileStore { viewServices.nostrProfileStore }

    private var directoryOverlayTopInset: CGFloat {
        PlacesTabSplitPolicy.directoryTopContentInset(
            usesVerticalChromeRail: usesVerticalChromeRail,
            usesGlassChrome: theme.usesGlassChrome,
            measuredTopChromeHeight: measuredDirectoryTopChromeHeight,
            fallbackTopInset: floatingTopInset
        )
    }

    private var tabMode: PlacesTabMode {
        externalTabMode?.wrappedValue ?? internalTabMode
    }

    private func setTabMode(_ mode: PlacesTabMode) {
        if let externalTabMode {
            externalTabMode.wrappedValue = mode
        } else {
            internalTabMode = mode
        }
    }

    private var showGlobePickerBinding: Binding<Bool> {
        externalShowGlobePicker ?? $internalShowGlobePicker
    }

    private var showPublicProfileBinding: Binding<Bool> {
        externalShowPublicProfileSheet ?? $internalShowPublicProfileSheet
    }

    var body: some View {
        Group {
            if let layout = splitLayout {
                if let activeChannel = activeLocationChannel {
                    // Town Square: live Place Chat (leading) | Place Feed or GeoDM (trailing).
                    HStack(spacing: 0) {
                        roomContent(activeChannel)
                            .frame(width: layout.leadingWidth)
                            .environment(\.topCornerClearance, cornerClearance.forLeadingPane)

                        ContentColumnGap(width: layout.gapWidth)

                        townSquareTrailing(activeChannel)
                            .frame(width: layout.trailingWidth)
                            .environment(\.topCornerClearance, cornerClearance.forTrailingPane)
                    }
                } else {
                    // Live Globe Discovery: Places directory / Home Feed (leading) | interactive 3D Globe (trailing).
                    HStack(spacing: 0) {
                        placesDirectory
                            .frame(width: layout.leadingWidth)
                            .environment(\.topCornerClearance, cornerClearance.forLeadingPane)

                        ContentColumnGap(width: layout.gapWidth)

                        embeddedGlobePicker
                            .frame(width: layout.trailingWidth)
                            .environment(\.topCornerClearance, cornerClearance.forTrailingPane)
                    }
                }
            } else if let activeChannel = activeLocationChannel {
                roomContent(activeChannel)
            } else {
                placesDirectory
            }
        }
        .onAppear {
            reconcileLiveRefresh()
        }
        .onDisappear {
            if holdsLiveRefresh {
                holdsLiveRefresh = false
                locationChannelsModel.endLiveRefresh(owner: "placesTab")
            }
        }
        .onChange(of: scenePhase) { _, _ in
            reconcileLiveRefresh()
        }
        .onChange(of: tabMode) { _, _ in
            reconcileLiveRefresh()
        }
        .onChange(of: activeLocationChannel) { _, _ in
            reconcileLiveRefresh()
        }
        .onChange(of: locationChannelsModel.permissionState) { _, newValue in
            if newValue == .authorized {
                locationChannelsModel.refreshChannels()
            }
        }
        .alert(
            String(localized: "channel.share.precision_warning.title", defaultValue: "Share a precise location channel?", comment: "Title of the confirmation before sharing a neighborhood-or-finer geohash invite"),
            isPresented: $showSharePrecisionWarning
        ) {
            Button(String(localized: "channel.share.precision_warning.confirm", defaultValue: "Share Anyway", comment: "Confirms sharing a fine-precision location channel after the OpSec warning")) {
                if let gh = pendingShareGeohash {
                    activeSharePayload = ChannelSharePayload(text: ChannelShare.payload(forGeohash: gh))
                }
                pendingShareGeohash = nil
            }
            Button(String(localized: "common.cancel"), role: .cancel) {
                pendingShareGeohash = nil
            }
        } message: {
            Text(String(localized: "channel.share.precision_warning.message", defaultValue: "This channel covers a small area. An invite sent over SMS or iMessage is visible to the carrier and both handsets — it discloses interest in that place, not only that someone uses BitChat.", comment: "Body of the confirmation before sharing a fine-precision geohash invite"))
        }
        .sheet(item: $activeSharePayload) { payload in
            ShareActivityView(text: payload.text)
        }
        .sheet(isPresented: showPublicProfileBinding) {
            PublicProfileSheet(defaultNickname: appChromeModel.nickname)
        }
        #if os(iOS)
        .fullScreenCover(isPresented: showGlobePickerBinding, onDismiss: applyPickedGeohash) {
            globePicker
        }
        #else
        .sheet(isPresented: showGlobePickerBinding, onDismiss: applyPickedGeohash) {
            globePicker
        }
        #endif
    }

    private var railTitleHeader: some View {
        CompactRailTitleHeader(
            title: tabMode == .feed
                ? String(localized: "place_feed.mode.feed", defaultValue: "Feed", comment: "Segment label for Home Feed")
                : String(localized: "tab.places", defaultValue: "Places", comment: "Navigation item for Places location channels")
        )
        .stealthTripleTapPanicWipe {
            appChromeModel.requestPanicWipe()
        }
    }

    private var placesDirectory: some View {
        let topBar = AppTopBar {
            SectionNavMenu(
                currentTab: .places,
                items: navItems,
                onSelect: onSelectTab
            )
        } trailing: {
            placesTabModeToggle

            TopBarIconButton(
                systemImage: profileStore.isPublicHandleEnabled ? "person.crop.circle.fill" : "person.crop.circle",
                accessibilityLabel: String(localized: "public_profile.title", defaultValue: "Identity & Following", comment: "Button opening the Public Handle and Private Following sheet"),
                color: profileStore.isPublicHandleEnabled ? palette.accent : palette.secondary,
                action: { showPublicProfileBinding.wrappedValue = true }
            )
        }
        .stealthTripleTapPanicWipe {
            appChromeModel.requestPanicWipe()
        }

        let banners = PlacesDirectoryBannersView(
            mode: tabMode,
            panicWipeBlocked: appChromeModel.panicWipeBlocked,
            torBlocked: appChromeModel.torBlocked,
            torTransientStatus: appChromeModel.torTransientStatus
        )

        let scrollBody = Group {
            if tabMode == .feed {
                HomeFeedView(
                    senderNickname: appChromeModel.nickname,
                    topContentInset: directoryOverlayTopInset,
                    usesOverlayChrome: !usesVerticalChromeRail && theme.usesGlassChrome,
                    onSelectPlace: { gh, title in
                        let level = GeohashCoverage.level(forLength: gh.count)
                        let channel = GeohashChannel(level: level, geohash: gh)
                        activeLocationTitle = title
                        activeLocationChannel = channel
                        locationChannelsModel.selectPlaceChannel(channel)
                    },
                    onExplorePlaces: {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            setTabMode(.explore)
                        }
                    },
                    onOpenProfileSheet: {
                        showPublicProfileBinding.wrappedValue = true
                    }
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        locationPermissionCard
                        nearbyPlacesSection

                        let existingGeohashes = locationChannelsModel.availableChannels.map(\.geohash)
                            + locationChannelsModel.bookmarks
                        if let suggestion = QuickJoinSuggestion.visible(excluding: existingGeohashes) {
                            quickJoinCard(suggestion)
                        }

                        if !locationChannelsModel.bookmarks.isEmpty {
                            bookmarksSection(locationChannelsModel.bookmarks)
                        }

                        teleportSection
                    }
                    .padding(16)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }

        return Group {
            if usesVerticalChromeRail {
                VStack(spacing: 0) {
                    railTitleHeader
                    banners
                    scrollBody
                        .hideTopScrollEdgeEffect()
                }
            } else if theme.usesGlassChrome {
                Group {
                    if tabMode == .feed {
                        scrollBody
                    } else {
                        scrollBody
                            .contentMargins(.top, directoryOverlayTopInset, for: .scrollContent)
                            .contentMargins(.top, directoryOverlayTopInset, for: .scrollIndicators)
                    }
                }
                .overlay(alignment: .top) {
                    VStack(spacing: 0) {
                        topBar
                        banners
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        let current = measuredDirectoryTopChromeHeight ?? floatingTopInset
                        if abs(current - height) > 0.5 {
                            measuredDirectoryTopChromeHeight = height
                        }
                    }
                }
            } else {
                VStack(spacing: 0) {
                    topBar
                    banners
                    scrollBody
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemedRootBackground())
    }

    private var placesTabModeToggle: some View {
        HStack(spacing: 2) {
            ForEach(PlacesTabMode.allCases) { mode in
                let isSelected = tabMode == mode
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        setTabMode(mode)
                    }
                } label: {
                    Text(
                        mode == .explore
                            ? String(localized: "places.mode.explore", defaultValue: "Explore", comment: "Segment label for Places directory and globe")
                            : String(localized: "place_feed.mode.feed", defaultValue: "Feed", comment: "Segment label for Home Feed")
                    )
                    .bitchatFont(size: 12, weight: isSelected ? .semibold : .medium)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(isSelected ? palette.accent : Color.clear)
                    .foregroundColor(isSelected ? palette.accentForeground : palette.secondary)
                    .clipShape(Capsule())
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(palette.cardBackground)
        .overlay(
            Capsule().stroke(palette.cardBorder, lineWidth: 1)
        )
        .clipShape(Capsule())
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "place_feed.accessibility.mode_picker", defaultValue: "Place view mode", comment: "Accessibility label for the Explore / Feed mode switcher"))
    }

    @ViewBuilder
    private var locationPermissionCard: some View {
        switch locationChannelsModel.permissionState {
        case .notDetermined:
            ThemedCard {
                Text(String(localized: "places.permission.title", defaultValue: "Discover rooms around you", comment: "Headline prompting for location permission in Places tab"))
                    .bitchatFont(size: 16, weight: .semibold)
                    .foregroundColor(palette.primary)
                Text(String(localized: "places.permission.subtitle", defaultValue: "Your exact coordinates never leave your device — bitchat only computes broad area rooms like your neighborhood or city.", comment: "Explanation of privacy-preserving location rooms"))
                    .bitchatFont(size: 13)
                    .foregroundColor(palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    locationChannelsModel.enableLocationChannels()
                } label: {
                    Text(String(localized: "places.permission.cta", defaultValue: "Enable Nearby Places", comment: "CTA button to request location permission in Places tab"))
                        .bitchatFont(size: 14, weight: .semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(palette.accent)
                        .foregroundColor(palette.accentForeground)
                        .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
                }
                .buttonStyle(.plain)
            }

        case .denied, .restricted:
            ThemedCard {
                Text(String(localized: "location_channels.permission_denied"))
                    .bitchatFont(size: 13)
                    .foregroundColor(palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(String(localized: "location_channels.action.open_settings"), action: SystemSettings.location.open)
                    .bitchatFont(size: 13, weight: .semibold)
                    .foregroundColor(palette.accent)
                    .buttonStyle(.plain)
            }

        case .authorized:
            EmptyView()
        }
    }

    @ViewBuilder
    private var nearbyPlacesSection: some View {
        let nearby = locationChannelsModel.availableChannels.filter { $0.level != .building }
        if !nearby.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ThemedSectionLabel(text: String(localized: "places.section.around_you", defaultValue: "AROUND YOU", comment: "Section header for local place channels"))

                ThemedCard(padding: 0, spacing: 0) {
                    ForEach(Array(nearby.enumerated()), id: \.element.id) { index, channel in
                        let placeName = locationChannelsModel.locationName(for: channel.level)
                        let primaryTitle = (placeName?.isEmpty == false ? placeName! : channel.level.displayName)
                        let coverage = GeohashCoverage.string(forPrecision: channel.geohash.count)
                        let count = peerListModel.participantCount(for: channel.geohash)
                        placeRow(
                            title: primaryTitle,
                            subtitle: "\(channel.level.displayName) · \(coverage) · #\(channel.geohash)",
                            count: count,
                            geohash: channel.geohash
                        ) {
                            locationChannelsModel.markTeleported(for: channel.geohash, false)
                            locationChannelsModel.select(.location(channel))
                            activeLocationTitle = nil
                            activeLocationChannel = channel
                        }
                        if index < nearby.count - 1 {
                            Rectangle()
                                .fill(palette.divider)
                                .frame(height: 1)
                                .padding(.leading, 14)
                        }
                    }
                }
            }
        } else if locationChannelsModel.permissionState == .authorized {
            ThemedCard {
                if locationChannelsModel.locationLookupFailed {
                    HStack(spacing: 10) {
                        Image(systemName: "location.slash")
                            .foregroundColor(palette.secondary)
                            .accessibilityHidden(true)
                        Text(String(localized: "location_channels.location_unavailable", defaultValue: "Unable to find your location right now.", comment: "Shown in Places tab when CoreLocation fails to produce a fix"))
                            .bitchatFont(size: 13)
                            .foregroundColor(palette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button(String(localized: "location_notes.action.retry")) {
                            locationChannelsModel.refreshChannels()
                        }
                        .bitchatFont(size: 13, weight: .semibold)
                        .foregroundColor(palette.accent)
                        .buttonStyle(.plain)
                    }
                } else {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(String(localized: "location_channels.loading_nearby"))
                            .bitchatFont(size: 13)
                            .foregroundColor(palette.secondary)
                    }
                }
            }
        }
    }

    private func reconcileLiveRefresh() {
        let shouldHold = scenePhase == .active
            && tabMode == .explore
            && activeLocationChannel == nil
        if shouldHold && !holdsLiveRefresh {
            holdsLiveRefresh = true
            locationChannelsModel.beginLiveRefresh(owner: "placesTab")
        } else if !shouldHold && holdsLiveRefresh {
            holdsLiveRefresh = false
            locationChannelsModel.endLiveRefresh(owner: "placesTab")
        }
    }

    private func quickJoinCard(_ suggestion: QuickJoinSuggestion) -> some View {
        let coverage = GeohashCoverage.string(forPrecision: suggestion.geohash.count)
        let subtitle = "\(GeohashChannelLevel.region.displayName) · \(coverage) · #\(suggestion.geohash)"
        return VStack(alignment: .leading, spacing: 8) {
            ThemedSectionLabel(
                text: String(
                    localized: "location_channels.quick_join.title",
                    defaultValue: "Quick Join",
                    comment: "Section header in the location channels sheet for the one-tap suggestion of the region channel derived from the device region"
                ).localizedUppercase
            )

            Button {
                guard let channel = locationChannelsModel.teleport(to: suggestion.geohash) else { return }
                activeLocationTitle = suggestion.localizedName
                activeLocationChannel = channel
            } label: {
                ThemedCard {
                    HStack(spacing: 12) {
                        Text(suggestion.flag)
                            .font(.bitchatSystem(size: 22))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(suggestion.localizedName)
                                .bitchatFont(size: 15, weight: .semibold)
                                .foregroundColor(palette.primary)
                            Text(verbatim: subtitle)
                                .bitchatFont(size: 12)
                                .foregroundColor(palette.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.bitchatSystem(size: 12, weight: .semibold))
                            .flipsForRightToLeftLayoutDirection(true)
                            .foregroundColor(palette.secondary)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                String(
                    format: String(
                        localized: "location_channels.quick_join.join_label",
                        comment: "Accessibility label for the quick join row; %@ is the localized country/region name"
                    ),
                    locale: .current,
                    suggestion.localizedName
                )
            )
            .accessibilityValue(subtitle)
        }
    }

    private func bookmarksSection(_ bookmarks: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ThemedSectionLabel(text: String(localized: "places.section.saved", defaultValue: "SAVED PLACES", comment: "Section header for bookmarked places"))

            ThemedCard(padding: 0, spacing: 0) {
                ForEach(Array(bookmarks.enumerated()), id: \.element) { index, gh in
                    let level = GeohashCoverage.level(forLength: gh.count)
                    let channel = GeohashChannel(level: level, geohash: gh)
                    let resolvedName = locationChannelsModel.bookmarkNames[gh]
                    let title = (resolvedName?.isEmpty == false ? resolvedName! : "#\(gh)")
                    let coverage = GeohashCoverage.string(forPrecision: gh.count)
                    let count = peerListModel.participantCount(for: gh)
                    placeRow(
                        title: title,
                        subtitle: "\(level.displayName) · \(coverage) · #\(gh)",
                        count: count,
                        geohash: gh
                    ) {
                        activeLocationTitle = resolvedName
                        activeLocationChannel = channel
                        locationChannelsModel.selectPlaceChannel(channel)
                    }
                    .onAppear { locationChannelsModel.resolveBookmarkNameIfNeeded(for: gh) }

                    if index < bookmarks.count - 1 {
                        Rectangle()
                            .fill(palette.divider)
                            .frame(height: 1)
                            .padding(.leading, 14)
                    }
                }
            }
        }
    }

    private var teleportSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ThemedSectionLabel(text: String(localized: "places.section.explore", defaultValue: "EXPLORE ANYWHERE", comment: "Section header for globe and geohash teleport"))

            ThemedCard(spacing: 12) {
                if showsModalGlobeButton {
                    Button {
                        showGlobePickerBinding.wrappedValue = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "globe.americas.fill")
                                .font(.bitchatSystem(size: 15, weight: .semibold))
                                .foregroundColor(palette.locationAccent)
                                .frame(width: 32, height: 32)
                                .background(palette.locationAccent.opacity(0.14))
                                .clipShape(Circle())
                            Text(String(localized: "places.action.pick_on_globe", defaultValue: "Pick a Place on the Globe", comment: "Button to open the 3D globe picker"))
                                .bitchatFont(size: 15, weight: .medium)
                                .foregroundColor(palette.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.bitchatSystem(size: ChromeMetrics.rowChevronSize, weight: .semibold))
                                .flipsForRightToLeftLayoutDirection(true)
                                .foregroundColor(palette.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Rectangle()
                        .fill(palette.divider)
                        .frame(height: 1)
                }

                HStack(spacing: 8) {
                    Text(verbatim: "#")
                        .bitchatFont(size: 14)
                        .foregroundColor(palette.secondary)
                    TextField(
                        String(localized: "location_channels.custom_geohash_placeholder", defaultValue: "geohash", comment: "Placeholder in the field where a user types a geohash to join"),
                        text: $customGeohash
                    )
                        .textFieldStyle(.plain)
                        .bitchatFont(size: 14)
                        .foregroundColor(palette.primary)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .keyboardType(.asciiCapable)
                        #endif
                        .onChange(of: customGeohash) { _, newValue in
                            let filtered = newValue
                                .lowercased()
                                .replacingOccurrences(of: "#", with: "")
                                .filter { placesGeohashCharset.contains($0) }
                            if filtered.count > 12 {
                                customGeohash = String(filtered.prefix(12))
                            } else if filtered != newValue {
                                customGeohash = filtered
                            }
                        }
                        .onSubmit {
                            joinCustomGeohash()
                        }

                    Button(action: joinCustomGeohash) {
                        Text(String(localized: "places.action.join", defaultValue: "Join", comment: "Join custom geohash button"))
                            .bitchatFont(size: 13, weight: .semibold)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(palette.accent)
                            .foregroundColor(palette.accentForeground)
                            .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }

                if let customError {
                    Text(customError)
                        .bitchatFont(size: 12)
                        .foregroundColor(palette.alertRed)
                }
            }
        }
    }

    private func joinCustomGeohash() {
        let normalized = customGeohash.trimmed.lowercased()
        if normalized.isEmpty {
            if showsModalGlobeButton {
                showGlobePickerBinding.wrappedValue = true
            }
            return
        }
        guard let channel = locationChannelsModel.teleport(to: normalized) else {
            customError = String(localized: "location_channels.error.invalid_geohash", comment: "Error shown when a custom geohash is invalid")
            return
        }
        customError = nil
        activeLocationTitle = nil
        locationChannelsModel.resolveBookmarkNameIfNeeded(for: channel.geohash)
        activeLocationChannel = channel
    }

    private func placeRow(
        title: String,
        subtitle: String,
        count: Int,
        geohash: String,
        action: @escaping () -> Void
    ) -> some View {
        let isBookmarked = locationChannelsModel.isBookmarked(geohash)
        return HStack(spacing: 10) {
            Button(action: action) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(title)
                                .bitchatFont(size: 15, weight: count > 0 ? .semibold : .medium)
                                .foregroundColor(palette.primary)
                                .lineLimit(1)

                            if count > 0 {
                                Text(verbatim: "\(count)")
                                    .bitchatFont(size: 11, weight: .semibold)
                                    .foregroundColor(palette.locationAccent)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(palette.locationAccent.opacity(0.14))
                                    .clipShape(Capsule())
                            }
                        }
                        Text(subtitle)
                            .bitchatFont(size: 12)
                            .foregroundColor(palette.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(count > 0 ? "\(title), \(count), \(subtitle)" : "\(title), \(subtitle)")

            Button {
                locationChannelsModel.toggleBookmark(geohash)
            } label: {
                Image(systemName: isBookmarked ? "bookmark.fill" : "bookmark")
                    .font(.bitchatSystem(size: 15, weight: .medium))
                    .foregroundColor(isBookmarked ? palette.locationAccent : palette.secondary)
                    .frame(width: ChromeMetrics.iconTapSize, height: ChromeMetrics.iconTapSize)
                    .contentShape(Rectangle().inset(by: -4))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                String(
                    format: String(localized: "content.accessibility.toggle_bookmark", comment: "Accessibility label for toggling a geohash bookmark"),
                    locale: .current,
                    geohash
                )
            )
            .accessibilityValue(
                isBookmarked
                    ? String(localized: "places.accessibility.bookmarked", defaultValue: "Saved", comment: "Accessibility state for a bookmarked place")
                    : String(localized: "places.accessibility.not_bookmarked", defaultValue: "Not saved", comment: "Accessibility state for an unbookmarked place")
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .contextMenu {
            Button {
                requestShare(forGeohash: geohash)
            } label: {
                Label(
                    String(localized: "channel.share.action", defaultValue: "share channel", comment: "Share location channel"),
                    systemImage: "square.and.arrow.up"
                )
            }
        }
    }

    private var globePicker: some View {
        let initial: String = {
            if let active = activeLocationChannel {
                return active.geohash
            }
            return customGeohash.trimmed.lowercased()
        }()
        let beacons = GlobeActivityBeacon.buildBeacons(
            chatCounts: viewServices.geohashChatActivityTracker.activeGeohashCounts(),
            noteCounts: viewServices.locationNotesPool.activeNoteCounts(),
            bookmarks: locationChannelsModel.bookmarks
        )
        return GeohashPickerView(
            initialGeohash: initial,
            nearbyGeohashes: locationChannelsModel.availableChannels.map(\.geohash),
            activityBeacons: beacons,
            onSelect: { geohash in
                pickedGeohash = geohash
                showGlobePickerBinding.wrappedValue = false
            },
            onCancel: { showGlobePickerBinding.wrappedValue = false }
        )
    }

    private var embeddedGlobePicker: some View {
        let beacons = GlobeActivityBeacon.buildBeacons(
            chatCounts: viewServices.geohashChatActivityTracker.activeGeohashCounts(),
            noteCounts: viewServices.locationNotesPool.activeNoteCounts(),
            bookmarks: locationChannelsModel.bookmarks
        )
        return GeohashPickerView(
            initialGeohash: customGeohash.trimmed.lowercased(),
            nearbyGeohashes: locationChannelsModel.availableChannels.map(\.geohash),
            activityBeacons: beacons,
            isEmbedded: true,
            onSelect: { geohash in
                enterPickedGeohash(geohash)
            }
        )
    }

    private func applyPickedGeohash() {
        guard let geohash = pickedGeohash else { return }
        pickedGeohash = nil
        enterPickedGeohash(geohash)
    }

    private func enterPickedGeohash(_ geohash: String) {
        guard let channel = locationChannelsModel.teleport(to: geohash) else { return }
        activeLocationTitle = nil
        locationChannelsModel.resolveBookmarkNameIfNeeded(for: channel.geohash)
        activeLocationChannel = channel
    }

    private func requestShare(forGeohash geohash: String) {
        if ChannelShare.shouldWarn(forGeohash: geohash) {
            pendingShareGeohash = geohash
            showSharePrecisionWarning = true
        } else {
            activeSharePayload = ChannelSharePayload(text: ChannelShare.payload(forGeohash: geohash))
        }
    }
}
