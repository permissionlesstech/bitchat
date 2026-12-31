//
// PublicConversationPane.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import SwiftUI

/// The root preserves scroll state and the last measured chrome insets
/// when switching tabs or moving between a single pane and a split layout.
struct PublicTimelineViewport {
    var isAtBottom = true
    var windowCount = TransportConfig.uiWindowInitialCountPublic
    var topChromeHeight = ChromeMetrics.barHeight + 4
    var bottomChromeHeight: CGFloat = 54
}

/// Nearby and Places share one timeline and composer. A compact Places
/// room can instead show its feed and use the same search field as a filter.
@MainActor
struct PublicConversationPane: View {
    @Environment(AppChromeModel.self) private var appChromeModel
    @Environment(PublicChatModel.self) private var publicChatModel
    @Environment(PrivateConversationModel.self) private var privateConversationModel
    @Environment(LocationChannelsModel.self) private var locationChannelsModel
    @Environment(\.appTheme) private var appTheme
    @Environment(\.contentFlexLayout) private var flexLayout
    @ThemedPalette private var palette

    let header: ContentHeaderView
    let composer: ContentComposerView
    let placeChannel: GeohashChannel?
    let placeFeedDraft: PlaceFeedDraft
    let isShowingPlaceFeed: Bool
    @Bindable var search: PublicChatSearch
    @Binding var viewport: PublicTimelineViewport
    @Binding var showSidebar: Bool
    var isTextFieldFocused: FocusState<Bool>.Binding
    let onCloseSearch: () -> Void

    private var showsComposer: Bool {
        privateConversationModel.selectedPeerID == nil && !isShowingPlaceFeed
    }

    private var glassTopContentInset: CGFloat {
        appTheme.usesGlassChrome ? viewport.topChromeHeight : 0
    }

    private var glassBottomContentInset: CGFloat {
        appTheme.usesGlassChrome && showsComposer ? viewport.bottomChromeHeight : 0
    }

    var body: some View {
        Group {
            if let flexLayout, showsComposer {
                tabletopLayout(flexLayout)
            } else if appTheme.usesGlassChrome {
                glassLayout
            } else {
                stackedLayout
            }
        }
        .onChange(of: isShowingPlaceFeed) { _, _ in
            // Cancel pending chat jumps when the field becomes a feed filter.
            search.close()
        }
    }

    private func tabletopLayout(_ flex: ContentFlexLayout) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                roomHeader
                messageList
                    .background(appTheme.usesGlassChrome ? Color.clear : palette.background)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(height: flex.topHeight)

            ContentRowGap(height: flex.gapHeight)

            VStack(spacing: 0) {
                Spacer(minLength: 0)
                composer
            }
            .frame(height: flex.bottomHeight)
        }
    }

    /// Glass scrolls under floating chrome. Explicit content margins avoid
    /// double top-insetting the full-bleed timeline on iOS.
    private var glassLayout: some View {
        timeline
            .overlay(alignment: .top) {
                roomHeader
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        if abs(viewport.topChromeHeight - height) > 0.5 {
                            viewport.topChromeHeight = height
                        }
                    }
            }
            .overlay(alignment: .bottom) {
                if showsComposer {
                    composer
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            if abs(viewport.bottomChromeHeight - height) > 0.5 {
                                viewport.bottomChromeHeight = height
                            }
                        }
                }
            }
    }

    private var stackedLayout: some View {
        VStack(spacing: 0) {
            roomHeader
            timeline
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if showsComposer {
                composer
            }
        }
    }

    @ViewBuilder
    private var timeline: some View {
        if let placeChannel, isShowingPlaceFeed {
            PlaceFeedView(
                channel: placeChannel,
                senderNickname: appChromeModel.nickname,
                board: appChromeModel.boardManager,
                draft: placeFeedDraft,
                isTeleported: locationChannelsModel.teleported,
                searchQuery: search.isPresented ? search.query : "",
                topContentInset: glassTopContentInset,
                usesOverlayChrome: appTheme.usesGlassChrome
            )
        } else if appTheme.usesGlassChrome {
            messageList
        } else {
            messageList.background(palette.background)
        }
    }

    private var messageList: some View {
        PublicMessageListView(
            isAtBottom: $viewport.isAtBottom,
            windowCountPublic: $viewport.windowCount,
            showSidebar: $showSidebar,
            isTextFieldFocused: isTextFieldFocused,
            topContentInset: glassTopContentInset,
            bottomContentInset: glassBottomContentInset,
            highlightedMessageID: search.activeMessageID,
            jumpRequestID: search.jumpRequestID
        )
    }

    private var roomHeader: some View {
        let issue = ConnectivityIssue.resolve(
            bluetoothState: appChromeModel.bluetoothState,
            torBlocked: appChromeModel.torBlocked,
            torTransientStatus: placeChannel == nil ? nil : appChromeModel.torTransientStatus
        )
        return VStack(spacing: 0) {
            header
            if search.isPresented {
                if isShowingPlaceFeed {
                    ChatSearchBar.feedFilter(query: $search.query, onClose: onCloseSearch)
                } else {
                    chatSearchBar
                }
            }
            if appChromeModel.panicWipeBlocked {
                ConnectivityStatusBanner(issue: .panicWipeBlocked)
            }
            if let issue {
                ConnectivityStatusBanner(issue: issue)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: TransportConfig.uiAnimationMediumSeconds), value: issue)
    }

    private var chatSearchBar: some View {
        ChatSearchBar(
            query: $search.query,
            matchCount: search.matchCount,
            activeMatchIndex: search.activeIndex,
            onPrevious: search.previous,
            onNext: search.next,
            onClose: onCloseSearch
        )
        .onChange(of: search.query) { _, _ in
            search.scheduleRefresh(in: publicChatModel, queryChanged: true)
        }
        .onChange(of: publicChatModel.timelineRevision) { _, _ in
            search.scheduleRefresh(in: publicChatModel, queryChanged: false)
        }
        .onChange(of: publicChatModel.activeChannel) { _, _ in
            search.scheduleRefresh(in: publicChatModel, queryChanged: false)
        }
    }
}
