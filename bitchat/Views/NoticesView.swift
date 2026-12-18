//
// NoticesView.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

/// The offline mesh notices sheet behind the Nearby header's pin icon:
/// short bulletin-board notices synced phone-to-phone over BLE (`#mesh`).
struct NoticesView: View {
    let senderNickname: String
    @ObservedObject var board: BoardManager
    @ObservedObject private var moderationStore = ContentModerationStore.shared

    @ThemedPalette private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.dismiss) private var dismiss
    @State private var urgent = false
    /// Owned here, not in the bar, so transient view refreshes keep the draft.
    @State private var draft = ComposerTextDraft()
    /// Lifetime until the notice fades: the last mesh choice (else `.days7`).
    @State private var expiry: PostExpiry = PostExpiry.lastUsed(allowsPermanent: false)

    private var maxDraftLines: Int { dynamicTypeSize.isAccessibilitySize ? 5 : 3 }

    enum Strings {
        static let title = String(localized: "notices.title", defaultValue: "notices", comment: "Title prefix of the mesh notices sheet")
        static let meshDescription = String(localized: "notices.description.mesh", defaultValue: "pin short notices for people around you. they hop phone to phone, even offline, and disappear on their own after a few days.", comment: "Explainer for the mesh notices sheet")
        static let emptyTitle = String(localized: "board.empty_title", defaultValue: "no notices yet", comment: "Title shown when the board has no posts")
        static let emptySubtitle = String(localized: "board.empty_subtitle", defaultValue: "pin the first notice for people around here.", comment: "Subtitle shown when the board has no posts")
        static let urgentBadge = String(localized: "board.urgent_badge", defaultValue: "urgent", comment: "Badge shown on urgent board posts")
        static let urgentToggle = String(localized: "board.compose.urgent", defaultValue: "urgent", comment: "Label for the urgent toggle in the board composer")
        static let placeholder = String(localized: "board.compose.placeholder", defaultValue: "post a notice…", comment: "Placeholder for the board composer text field")
        static let send = String(localized: "board.accessibility.post", defaultValue: "Post notice", comment: "Accessibility label for the board post button")
        static let deleteAction = String(localized: "board.action.delete", defaultValue: "delete", comment: "Delete action for own board posts")

        @MainActor
        static func fades(_ expiresAt: Date) -> String {
            String(
                format: String(localized: "notices.fades", defaultValue: "fades %@", comment: "Shown on notices with an expiry; placeholder is a localized relative time like 'in 23h'"),
                locale: .current,
                PlaceFeedTimestamp.relativeFormatter.localizedString(for: expiresAt, relativeTo: Date())
            )
        }

        static func rowAccessibilityLabel(author: String, content: String, urgent: Bool) -> String {
            let base = String(
                format: String(localized: "board.accessibility.post_row", defaultValue: "Notice from %@: %@", comment: "Accessibility label for a board post row"),
                locale: .current,
                author, content
            )
            return urgent ? "\(urgentBadge), \(base)" : base
        }
    }

    var body: some View {
        let visibleItems = board.posts(forGeohash: "")
            .map(NoticeItem.init(post:))
            .filter { item in
                guard !moderationStore.isContentHidden(item.id) else { return false }
                if let authorKey = item.boardAuthorSigningKeyHex,
                   moderationStore.isBoardAuthorBlocked(authorKey) {
                    return false
                }
                return true
            }
        VStack(spacing: 0) {
            headerSection
            NoticesList(
                items: visibleItems,
                board: board,
                onReportNotice: { item, reason in
                    moderationStore.reportAndHideContent(id: item.id, reason: reason)
                },
                onBlockAuthor: { authorKey in
                    moderationStore.blockBoardAuthor(signingKeyHex: authorKey)
                }
            )
            NoticesComposerBar(
                maxDraftLines: maxDraftLines,
                draft: draft,
                urgent: $urgent,
                expiry: $expiry,
                onSubmit: { content in send(content) }
            )
        }
        .themedSurface()
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 440, minHeight: 620, idealHeight: 680)
        #endif
        .themedSheetBackground()
        .onAppear {
            board.pruneExpired()
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            ThemedSheetHeader(
                title: Strings.title.capitalized,
                subtitle: "#mesh",
                onClose: { dismiss() }
            )

            Text(Strings.meshDescription)
                .bitchatFont(size: 12)
                .foregroundColor(palette.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, ChromeMetrics.sheetHeaderHorizontalPadding)
                .padding(.top, 2)
                .padding(.bottom, 10)
                .themedSurface()
        }
    }

    private func send(_ content: String) -> Bool {
        guard let lifetime = expiry.duration ?? PostExpiry.defaultMesh.duration else {
            return false
        }
        let sent = board.createPost(
            content: content,
            geohash: "",
            urgent: urgent,
            lifetime: lifetime,
            nickname: senderNickname
        )
        if sent {
            urgent = false
        }
        return sent
    }
}

/// Isolated composer child view so typing in the Notices sheet never
/// invalidates `NoticesView.body` or rebuilds `NoticesList`.
private struct NoticesComposerBar: View {
    let maxDraftLines: Int
    @Bindable var draft: ComposerTextDraft
    @Binding var urgent: Bool
    @Binding var expiry: PostExpiry
    let onSubmit: (String) -> Bool

    @ThemedPalette private var palette

    private var sendEnabled: Bool {
        let trimmed = draft.text.trimmed
        return !trimmed.isEmpty && trimmed.utf8.count <= BoardWireConstants.contentMaxBytes
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    urgent.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: urgent ? "exclamationmark.triangle.fill" : "exclamationmark.triangle")
                            .font(.system(size: 11, weight: .semibold))
                        Text(NoticesView.Strings.urgentToggle)
                            .bitchatFont(size: 11, weight: .semibold)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(urgent ? palette.alertRed.opacity(0.16) : palette.cardBackground)
                    .foregroundColor(urgent ? palette.alertRed : palette.secondary)
                    .overlay(
                        Capsule()
                            .stroke(urgent ? palette.alertRed.opacity(0.4) : palette.cardBorder, lineWidth: 1)
                    )
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(NoticesView.Strings.urgentToggle)

                Spacer()

                PostExpiryMenu(selection: $expiry, allowsPermanent: false)
            }
            .padding(.horizontal, 14)

            HStack(alignment: .bottom, spacing: 8) {
                TextField(NoticesView.Strings.placeholder, text: $draft.text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .bitchatFont(size: 15)
                    .foregroundColor(palette.primary)
                    .privacyAutocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.sentences)
                    #endif
                    .lineLimit(1...maxDraftLines)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 8)
                    .themedInputBackground()
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    guard let content = draft.text.trimmedOrNilIfEmpty else { return }
                    if onSubmit(content) {
                        draft.text = ""
                    }
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundColor(sendEnabled ? palette.accent : palette.secondary.opacity(0.4))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .disabled(!sendEnabled)
                .accessibilityLabel(NoticesView.Strings.send)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .themedChromePanel(edge: .bottom)
        }
        .padding(.top, 6)
        .padding(.bottom, 4)
    }
}

/// Renders mesh-local notices with delete actions for own posts.
private struct NoticesList: View {
    let items: [NoticeItem]
    let board: BoardManager
    let onReportNotice: (NoticeItem, ContentReportReason) -> Void
    let onBlockAuthor: (String) -> Void

    @ThemedPalette private var palette
    @State private var noticePendingReport: NoticeItem?
    @State private var pendingReportReason: ContentReportReason?
    @State private var noticePendingBlock: NoticeItem?

    private typealias Strings = NoticesView.Strings

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if items.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "pin")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundColor(palette.secondary)
                            .frame(width: 52, height: 52)
                            .background(palette.cardBackground)
                            .clipShape(Circle())
                        Text(Strings.emptyTitle)
                            .bitchatFont(size: 15, weight: .semibold)
                            .foregroundColor(palette.primary)
                        Text(Strings.emptySubtitle)
                            .bitchatFont(size: 13)
                            .foregroundColor(palette.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                    .padding(.horizontal, 24)
                } else {
                    ForEach(items) { item in
                        row(item)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .scrollDismissesKeyboard(.interactively)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .alert(
            String(
                format: String(localized: "contact.detail.block_confirm_title", defaultValue: "Block %@?", comment: "Confirmation dialog title before blocking a contact"),
                locale: .current,
                noticePendingBlock?.author ?? ""
            ),
            isPresented: Binding(
                get: { noticePendingBlock != nil },
                set: { if !$0 { noticePendingBlock = nil } }
            )
        ) {
            Button(
                String(localized: "content.actions.block", defaultValue: "Block", comment: "Destructive action to block a peer"),
                role: .destructive
            ) {
                if let key = noticePendingBlock?.boardAuthorSigningKeyHex {
                    onBlockAuthor(key)
                }
                noticePendingBlock = nil
            }
            Button(String(localized: "common.cancel"), role: .cancel) {
                noticePendingBlock = nil
            }
        }
        .confirmationDialog(
            String(localized: "moderation.report.title", defaultValue: "Report & Hide Content", comment: "Confirmation dialog title when reporting and hiding content"),
            isPresented: Binding(
                get: { noticePendingReport != nil && pendingReportReason == nil },
                set: { if !$0 && pendingReportReason == nil { noticePendingReport = nil } }
            ),
            titleVisibility: .visible
        ) {
            ForEach(ContentReportReason.allCases) { reason in
                Button(reason.localizedTitle) {
                    pendingReportReason = reason
                }
            }
            Button(String(localized: "common.cancel"), role: .cancel) {
                noticePendingReport = nil
            }
        } message: {
            Text(String(localized: "moderation.report.message", defaultValue: "This hides the content on your device immediately. You can also block the author so their future posts stay hidden.", comment: "Explanation in report and hide content confirmation"))
        }
        .confirmationDialog(
            String(localized: "moderation.report.title", defaultValue: "Report & Hide Content", comment: "Confirmation dialog title when reporting and hiding content"),
            isPresented: Binding(
                get: { noticePendingReport != nil && pendingReportReason != nil },
                set: {
                    if !$0 {
                        pendingReportReason = nil
                        noticePendingReport = nil
                    }
                }
            ),
            titleVisibility: .visible
        ) {
            Button(
                String(localized: "moderation.report.hide_only", defaultValue: "Report & Hide", comment: "Button to report and hide a single post or message"),
                role: .destructive
            ) {
                if let item = noticePendingReport, let reason = pendingReportReason {
                    onReportNotice(item, reason)
                }
                pendingReportReason = nil
                noticePendingReport = nil
            }
            if let key = noticePendingReport?.boardAuthorSigningKeyHex {
                Button(
                    String(localized: "moderation.report.hide_and_block", defaultValue: "Hide & Block Author", comment: "Button to hide the reported content and block its author"),
                    role: .destructive
                ) {
                    if let item = noticePendingReport, let reason = pendingReportReason {
                        onReportNotice(item, reason)
                    }
                    onBlockAuthor(key)
                    pendingReportReason = nil
                    noticePendingReport = nil
                }
            }
            Button(String(localized: "common.cancel"), role: .cancel) {
                pendingReportReason = nil
                noticePendingReport = nil
            }
        } message: {
            Text(String(localized: "moderation.report.message", defaultValue: "This hides the content on your device immediately. You can also block the author so their future posts stay hidden.", comment: "Explanation in report and hide content confirmation"))
        }
    }

    private func canDelete(_ item: NoticeItem) -> Bool {
        guard case .board(let post) = item.source else { return false }
        return board.isOwnPost(post)
    }

    private func delete(_ item: NoticeItem) {
        guard case .board(let post) = item.source else { return }
        board.deletePost(post, notesManager: nil)
    }

    private func row(_ item: NoticeItem) -> some View {
        let isOwn = canDelete(item)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if item.isUrgent {
                    HStack(spacing: 3) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text(Strings.urgentBadge)
                            .bitchatFont(size: 10, weight: .semibold)
                    }
                    .foregroundColor(palette.alertRed)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.alertRed.opacity(0.14))
                    .clipShape(Capsule())
                }
                Text(verbatim: "@\(item.author)")
                    .bitchatFont(size: 13, weight: .semibold)
                    .foregroundColor(palette.primary)
                    .lineLimit(1)
                Text(PlaceFeedTimestamp.text(for: item.createdAt))
                    .bitchatFont(size: 11)
                    .foregroundColor(palette.secondary)
                if let expiresAt = item.expiresAt, expiresAt > Date() {
                    Text(Strings.fades(expiresAt))
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.secondary.opacity(0.8))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if isOwn {
                    Button {
                        delete(item)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(palette.secondary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Strings.deleteAction)
                } else {
                    Menu {
                        Button {
                            noticePendingReport = item
                        } label: {
                            Label(
                                String(localized: "content.actions.report", defaultValue: "Report & Hide", comment: "Action to report and hide objectionable content"),
                                systemImage: "flag"
                            )
                        }
                        if item.boardAuthorSigningKeyHex != nil {
                            Button(role: .destructive) {
                                noticePendingBlock = item
                            } label: {
                                Label(
                                    String(localized: "content.actions.block"),
                                    systemImage: "hand.raised.slash"
                                )
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(palette.secondary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .accessibilityLabel(String(localized: "content.actions.title"))
                }
            }
            Text(item.content)
                .bitchatFont(size: 14)
                .foregroundColor(palette.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                .stroke(item.isUrgent ? palette.alertRed.opacity(0.35) : palette.cardBorder, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Strings.rowAccessibilityLabel(author: item.author, content: item.content, urgent: item.isUrgent))
        .accessibilityActions {
            if isOwn {
                Button(Strings.deleteAction) { delete(item) }
            }
        }
    }
}
