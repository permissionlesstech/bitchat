//
// FeedAuthorProfileSheet.swift
// bitchat
//
// Author profile sheet presented when tapping a post or reply author in
// Place Feed, Home Feed, or PlaceThreadSheet. Surfaces display name, trust
// badges, NIP-05, bio, npub copy, private Follow/Unfollow (recording the
// author's source geohash so their per-place updates appear in Home Feed),
// and Block/Unblock safety controls.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import SwiftUI

struct FeedAuthorProfileTarget: Identifiable, Equatable {
    let pubkeyHex: String
    let fallbackNickname: String?
    let sourceGeohash: String?
    let isOwn: Bool

    var id: String { pubkeyHex.lowercased() }
}

struct FeedAuthorProfileSheet: View {
    let target: FeedAuthorProfileTarget
    var onBlock: (() -> Void)? = nil

    private let followsStore = NostrFollowsStore.shared
    private let profileStore = NostrProfileStore.shared

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @ThemedPalette private var palette

    @State private var copiedNpub = false
    @State private var showBlockConfirm = false
    @State private var isBlocked = false

    private var normalizedHex: String {
        NostrProtocol.normalizePubkeyHex(target.pubkeyHex) ?? target.pubkeyHex.lowercased()
    }

    private var resolvedName: String {
        profileStore.displayName(for: normalizedHex, fallbackNickname: target.fallbackNickname)
    }

    private var profile: NostrProtocol.ProfileMetadata? {
        profileStore.profile(for: normalizedHex)
    }

    private var trust: FeedAuthorTrust {
        LocalWebOfTrustService.shared.trust(forNostrPubkey: normalizedHex)
    }

    private var authorSuffix: String {
        String(normalizedHex.suffix(4))
    }

    private var npub: String? {
        guard let data = Data(hexString: normalizedHex), data.count == 32 else { return nil }
        return try? Bech32.encode(hrp: "npub", data: data)
    }

    private var avatarColor: Color {
        target.isOwn
            ? PeerColorContrast.selfColor(isDark: colorScheme == .dark)
            : Color(peerSeed: normalizedHex, isDark: colorScheme == .dark)
    }

    private var isExplicitlyFollowing: Bool {
        followsStore.isExplicitlyFollowing(normalizedHex)
    }

    private var isFollowing: Bool {
        followsStore.isFollowing(normalizedHex)
    }

    private var normalizedSourceGeohash: String? {
        NostrFollowsStore.FollowedAuthor.normalizedGeohash(target.sourceGeohash)
    }

    var body: some View {
        VStack(spacing: 0) {
            ThemedSheetHeader(
                title: String(localized: "contact.detail.title", defaultValue: "Contact Info", comment: "Title of the author profile sheet"),
                onClose: { dismiss() }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    profileCard

                    if let npub {
                        npubCard(npub)
                    }

                    if !target.isOwn {
                        safetyCard
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
        }
        .themedSurface()
        .themedSheetBackground()
        .foregroundColor(palette.primary)
        .onAppear {
            isBlocked = LocalWebOfTrustService.shared.blockedNostrPubkeys().contains(normalizedHex)
            if isExplicitlyFollowing, let gh = normalizedSourceGeohash {
                followsStore.recordSourceGeohash(gh, for: normalizedHex)
            }
            if isFollowing || normalizedSourceGeohash == nil {
                profileStore.ensureProfiles(for: [normalizedHex])
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: SecureIdentityStateManager.blockedUsersDidChangeNotification)) { _ in
            isBlocked = LocalWebOfTrustService.shared.blockedNostrPubkeys().contains(normalizedHex)
        }
        .alert(
            String(
                format: String(localized: "contact.detail.block_confirm_title", defaultValue: "Block %@?", comment: "Confirmation dialog title before blocking an author"),
                locale: .current,
                resolvedName
            ),
            isPresented: $showBlockConfirm
        ) {
            Button(
                String(localized: "content.actions.block", defaultValue: "Block", comment: "Destructive action to block an author"),
                role: .destructive
            ) {
                LocalWebOfTrustService.shared.blockNostrAuthor(normalizedHex)
                followsStore.unfollow(normalizedHex)
                isBlocked = true
                onBlock?()
                dismiss()
            }
            Button(String(localized: "common.cancel"), role: .cancel) {}
        }
        #if os(macOS)
        .frame(minWidth: 380, idealWidth: 420, minHeight: 380, idealHeight: 440)
        #endif
    }

    private var profileCard: some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(avatarColor.opacity(0.18))
                            .frame(width: 54, height: 54)
                        Text(verbatim: String(resolvedName.prefix(1)).uppercased())
                            .bitchatFont(size: 22, weight: .bold)
                            .foregroundColor(avatarColor)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            Text(verbatim: "@\(resolvedName)")
                                .bitchatFont(size: 18, weight: .bold)
                                .foregroundColor(palette.primary)
                                .lineLimit(1)

                            Text(verbatim: "#\(authorSuffix)")
                                .bitchatFont(size: 12, weight: .medium)
                                .foregroundColor(palette.secondary)
                                .lineLimit(1)
                        }

                        if let nip05 = profile?.nip05, !nip05.isEmpty {
                            Text(verbatim: nip05)
                                .bitchatFont(size: 12, weight: .medium)
                                .foregroundColor(palette.locationAccent)
                                .lineLimit(1)
                        }

                        badgesRow
                    }

                    Spacer(minLength: 0)
                }

                if let about = profile?.about, !about.isEmpty {
                    Text(verbatim: about)
                        .bitchatFont(size: 13)
                        .foregroundColor(palette.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !target.isOwn {
                    followActionSection
                }
            }
        }
    }

    @ViewBuilder
    private var badgesRow: some View {
        let showRow = trust.isTrusted || normalizedSourceGeohash != nil
        if showRow {
            HStack(spacing: 6) {
                if case .verified = trust {
                    HStack(spacing: 3) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.bitchatSystem(size: 9, weight: .semibold))
                        Text(String(localized: "place_feed.badge.verified", defaultValue: "verified", comment: "Badge for an author directly verified in person"))
                            .bitchatFont(size: 10, weight: .semibold)
                    }
                    .foregroundColor(.green)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.green.opacity(0.14))
                    .clipShape(Capsule())
                } else if case .vouched = trust {
                    HStack(spacing: 3) {
                        Image(systemName: "person.badge.shield.checkmark.fill")
                            .font(.bitchatSystem(size: 9, weight: .semibold))
                        Text(String(localized: "place_feed.badge.vouched", defaultValue: "vouched", comment: "Badge for an author transitively vouched by verified peers"))
                            .bitchatFont(size: 10, weight: .semibold)
                    }
                    .foregroundColor(palette.locationAccent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.locationAccent.opacity(0.14))
                    .clipShape(Capsule())
                }

                if let gh = normalizedSourceGeohash {
                    HStack(spacing: 3) {
                        Image(systemName: "mappin.and.ellipse")
                            .font(.bitchatSystem(size: 9, weight: .semibold))
                        Text(verbatim: "#\(gh)")
                            .bitchatFont(size: 10, weight: .medium)
                    }
                    .foregroundColor(palette.locationAccent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.locationAccent.opacity(0.12))
                    .clipShape(Capsule())
                }
            }
        }
    }

    private var followActionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            let isContactOnlyFollow = isFollowing && !isExplicitlyFollowing
            Button {
                if isExplicitlyFollowing {
                    followsStore.unfollow(normalizedHex)
                } else if followsStore.follow(
                    normalizedHex,
                    alias: resolvedName,
                    sourceGeohash: normalizedSourceGeohash
                ) {
                    profileStore.ensureProfiles(for: [normalizedHex])
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isFollowing ? "checkmark" : "person.badge.plus")
                        .font(.bitchatSystem(size: 13, weight: .semibold))
                    Text(
                        isFollowing
                            ? String(localized: "public_profile.status.following", defaultValue: "Following", comment: "Button indicating author is currently followed")
                            : String(localized: "public_profile.action.follow", defaultValue: "Follow", comment: "Button to follow an author")
                    )
                    .bitchatFont(size: 14, weight: .semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(isFollowing ? palette.accent.opacity(0.14) : palette.accent)
                .foregroundColor(isFollowing ? palette.accent : palette.accentForeground)
                .overlay(
                    RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous)
                        .stroke(isFollowing ? palette.accent.opacity(0.35) : Color.clear, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(isContactOnlyFollow)

            Text(String(localized: "public_profile.following.privacy_note", defaultValue: "Stored only in your device Keychain and never published as a public follow list. Contacts with Nostr keys are included automatically.", comment: "Privacy explanation for private local-only following"))
                .bitchatFont(size: 11)
                .foregroundColor(palette.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func npubCard(_ npub: String) -> some View {
        ThemedCard {
            HStack(spacing: 8) {
                Text(verbatim: abbreviatedNpub(npub))
                    .bitchatFont(size: 12, weight: .medium)
                    .foregroundColor(palette.secondary)
                    .lineLimit(1)
                Spacer()
                Button {
                    ClipboardHelper.copy(npub)
                    copiedNpub = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                        copiedNpub = false
                    }
                } label: {
                    Label(
                        copiedNpub
                            ? String(localized: "public_profile.action.copied", defaultValue: "Copied", comment: "Confirmation after copying npub")
                            : String(localized: "public_profile.action.copy_npub", defaultValue: "Copy npub", comment: "Button copying npub"),
                        systemImage: copiedNpub ? "checkmark" : "doc.on.doc"
                    )
                    .bitchatFont(size: 12, weight: .semibold)
                    .foregroundColor(palette.accent)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var safetyCard: some View {
        ThemedCard {
            Button(role: isBlocked ? nil : .destructive) {
                if isBlocked {
                    LocalWebOfTrustService.shared.unblockNostrAuthor(normalizedHex)
                    isBlocked = false
                } else {
                    showBlockConfirm = true
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: isBlocked ? "hand.raised.slash" : "hand.raised.fill")
                        .font(.bitchatSystem(size: 14, weight: .medium))
                        .frame(width: 22)
                    Text(
                        isBlocked
                            ? String(localized: "contact.detail.unblock", defaultValue: "Unblock Contact", comment: "Action to unblock a blocked author")
                            : String(localized: "contact.detail.block", defaultValue: "Block Contact", comment: "Action to block an author")
                    )
                    .bitchatFont(size: 14, weight: .medium)
                    Spacer()
                }
                .foregroundColor(isBlocked ? palette.accent : .red)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func abbreviatedNpub(_ npub: String) -> String {
        guard npub.count > 20 else { return npub }
        return "\(npub.prefix(12))…\(npub.suffix(6))"
    }
}
