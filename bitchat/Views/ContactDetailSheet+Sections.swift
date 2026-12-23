//
// ContactDetailSheet+Sections.swift
// bitchat
//

import BitFoundation
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

extension ContactDetailSheet {
    func sharedMediaCard(urls: [URL]) -> some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(String(localized: "contact.detail.shared_media", defaultValue: "Shared Media", comment: "Section header for shared media in contact detail sheet"))
                        .bitchatFont(size: 13, weight: .semibold)
                        .foregroundColor(palette.primary)
                    Spacer()
                    Text(verbatim: "\(urls.count)")
                        .bitchatFont(size: 12, weight: .medium)
                        .foregroundColor(palette.secondary)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(urls.prefix(12), id: \.self) { url in
                            ContactMediaThumbnail(url: url)
                        }
                    }
                }
            }
        }
    }

    func sharedGroupsCard(groups: [BitchatGroup]) -> some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(localized: "contact.detail.shared_groups", defaultValue: "Groups in Common", comment: "Section header for shared private groups in contact detail sheet"))
                    .bitchatFont(size: 13, weight: .semibold)
                    .foregroundColor(palette.primary)

                ForEach(Array(groups.enumerated()), id: \.element.groupID) { index, group in
                    if index > 0 {
                        Divider().background(palette.divider)
                    }
                    Button {
                        if let onOpenConversation = actions.onOpenConversation {
                            onOpenConversation(group.peerID)
                        } else {
                            privateConversationModel.openConversation(for: group.peerID)
                        }
                        dismiss()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "person.3.fill")
                                .font(.bitchatSystem(size: 13, weight: .semibold))
                                .foregroundColor(palette.accent)
                                .frame(width: 28, height: 28)
                                .background(palette.accent.opacity(0.14))
                                .clipShape(Circle())

                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: group.name)
                                    .bitchatFont(size: 14, weight: .semibold)
                                    .foregroundColor(palette.primary)
                                Text(
                                    String(
                                        format: String(localized: "group.info.members_count", defaultValue: "%lld members", comment: "Member count subtitle for a shared group"),
                                        locale: .current,
                                        group.members.count
                                    )
                                )
                                .bitchatFont(size: 11)
                                .foregroundColor(palette.secondary)
                            }

                            Spacer()

                            Image(systemName: "chevron.right")
                                .font(.bitchatSystem(size: ChromeMetrics.rowChevronSize, weight: .semibold))
                                .flipsForRightToLeftLayoutDirection(true)
                                .foregroundColor(palette.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    func nostrIdentityCard(
        npub: String,
        pubkeyHex: String?,
        displayName: String,
        sourceGeohash: String?
    ) -> some View {
        let followsStore = viewServices.nostrFollowsStore
        let profileStore = viewServices.nostrProfileStore
        let normalizedHex = pubkeyHex.flatMap { NostrProtocol.normalizePubkeyHex($0) }
        let isFollowing = normalizedHex.map { followsStore.isFollowing($0) } ?? false
        let isExplicitlyFollowing = normalizedHex.map { followsStore.isExplicitlyFollowing($0) } ?? false
        let isContactOnlyFollow = isFollowing && !isExplicitlyFollowing

        return ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield.fill")
                        .font(.bitchatSystem(size: 16, weight: .semibold))
                        .foregroundColor(.purple)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "fingerprint.title", defaultValue: "Security Verification", comment: "Title for security section"))
                            .bitchatFont(size: 14, weight: .semibold)
                            .foregroundColor(palette.primary)
                        Text(String(localized: "content.private.transport.nostr_geo", defaultValue: "Encrypted · Nostr location DM", comment: "Nostr DM encryption summary"))
                            .bitchatFont(size: 12)
                            .foregroundColor(palette.secondary)
                    }

                    Spacer()
                }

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
                .padding(10)
                .background(palette.background)
                .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))

                if let normalizedHex {
                    Button {
                        if isExplicitlyFollowing {
                            followsStore.unfollow(normalizedHex)
                        } else if followsStore.follow(
                            normalizedHex,
                            alias: displayName,
                            sourceGeohash: sourceGeohash
                        ) {
                            profileStore.ensureProfiles(for: [normalizedHex])
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isFollowing ? "checkmark" : "person.badge.plus")
                                .font(.bitchatSystem(size: 13, weight: .semibold))
                            Text(
                                isFollowing
                                    ? String(localized: "public_profile.status.following", defaultValue: "Following", comment: "Button indicating contact is followed in Home Feed")
                                    : String(localized: "public_profile.action.follow", defaultValue: "Follow", comment: "Button to follow this Nostr author in Home Feed")
                            )
                            .bitchatFont(size: 13, weight: .semibold)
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
                }
            }
        }
    }

    static func shouldExpandFingerprints(
        override: Bool?,
        canToggleVerification: Bool,
        isVerified: Bool
    ) -> Bool {
        override ?? (canToggleVerification && !isVerified)
    }

    func securityCard(fpState: FingerprintPresentationState) -> some View {
        let isFingerprintsExpanded = Self.shouldExpandFingerprints(
            override: showFingerprintsOverride,
            canToggleVerification: fpState.canToggleVerification,
            isVerified: fpState.isVerified
        )
        return ThemedCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: fpState.isVerified ? "checkmark.shield.fill" : "lock.shield.fill")
                        .font(.bitchatSystem(size: 16, weight: .semibold))
                        .foregroundColor(fpState.isVerified ? .green : palette.accent)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "fingerprint.title", defaultValue: "Security Verification", comment: "Title for security verification section"))
                            .bitchatFont(size: 14, weight: .semibold)
                            .foregroundColor(palette.primary)
                        Text(fpState.encryptionStatus.description)
                            .bitchatFont(size: 12)
                            .foregroundColor(palette.secondary)
                    }

                    Spacer()

                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showFingerprintsOverride = !isFingerprintsExpanded
                        }
                    } label: {
                        Image(systemName: isFingerprintsExpanded ? "chevron.up" : "chevron.down")
                            .font(.bitchatSystem(size: 12, weight: .semibold))
                            .foregroundColor(palette.secondary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle().inset(by: -8))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "fingerprint.title", defaultValue: "Security Verification", comment: "Title for security verification section"))
                    .accessibilityValue(
                        isFingerprintsExpanded
                            ? String(localized: "common.expanded", defaultValue: "Expanded", comment: "Accessibility state for an expanded disclosure section")
                            : String(localized: "common.collapsed", defaultValue: "Collapsed", comment: "Accessibility state for a collapsed disclosure section")
                    )
                }

                if fpState.isVouched && !fpState.isVerified {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.seal")
                                .font(.bitchatSystem(size: 12))
                                .foregroundColor(.teal)
                            Text(
                                String(
                                    format: String(localized: "fingerprint.message.vouched_by", comment: "Vouched-by count"),
                                    locale: .current,
                                    fpState.voucherCount
                                )
                            )
                            .bitchatFont(size: 12)
                            .foregroundColor(.teal)
                        }

                        if !fpState.voucherNames.isEmpty {
                            Text(verbatim: fpState.voucherNames.joined(separator: ", "))
                                .bitchatFont(size: 11)
                                .foregroundColor(palette.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                if isFingerprintsExpanded {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(String(localized: "fingerprint.their_label"))
                            .bitchatFont(size: 11, weight: .bold)
                            .foregroundColor(palette.secondary)

                        if let fp = fpState.theirFingerprint {
                            fingerprintBlock(fp)
                        } else {
                            Text(String(localized: "fingerprint.handshake_pending"))
                                .bitchatFont(size: 12)
                                .foregroundColor(.orange)
                        }

                        Text(String(localized: "fingerprint.your_label"))
                            .bitchatFont(size: 11, weight: .bold)
                            .foregroundColor(palette.secondary)
                            .padding(.top, 4)

                        fingerprintBlock(fpState.myFingerprint)

                        if fpState.canToggleVerification && !fpState.isVerified {
                            Text(
                                String(
                                    format: String(localized: "fingerprint.message.verify_hint", comment: "Instruction to compare fingerprints with a named peer"),
                                    locale: .current,
                                    fpState.peerNickname
                                )
                            )
                            .bitchatFont(size: 11)
                            .foregroundColor(palette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                        }
                    }
                }

                HStack(spacing: 8) {
                    if fpState.canToggleVerification {
                        Button {
                            if fpState.isVerified {
                                verificationModel.unverifyFingerprint(for: peerID)
                            } else {
                                verificationModel.verifyFingerprint(for: peerID)
                            }
                        } label: {
                            Text(fpState.isVerified
                                ? String(localized: "fingerprint.action.remove_verification", defaultValue: "Remove verification", comment: "Contact sheet button that removes a peer's verified status")
                                : String(localized: "fingerprint.action.mark_verified", defaultValue: "Mark as verified", comment: "Contact sheet button that marks a peer as verified"))
                                .bitchatFont(size: 13, weight: .semibold)
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9)
                                .background(fpState.isVerified ? Color(red: 0.75, green: 0.12, blue: 0.12) : Color(red: 0.08, green: 0.50, blue: 0.22))
                                .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        showQRVerifySheet = true
                    } label: {
                        Label(
                            String(localized: "contact.detail.verify_qr", defaultValue: "Verify QR", comment: "Button to open QR code verification sheet"),
                            systemImage: "qrcode"
                        )
                        .bitchatFont(size: 13, weight: .semibold)
                        .foregroundColor(palette.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(palette.background)
                        .overlay(
                            RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous)
                                .stroke(palette.cardBorder, lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func fingerprintBlock(_ fingerprint: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(verbatim: formattedFingerprint(fingerprint))
                .bitchatFont(size: 12)
                .foregroundColor(palette.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                ClipboardHelper.copy(fingerprint)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.bitchatSystem(size: 12))
                    .foregroundColor(palette.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "common.copy", defaultValue: "Copy", comment: "Copy fingerprint"))
        }
        .padding(10)
        .background(palette.background)
        .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
    }

    func safetyCard(
        convPeerID: PeerID?,
        displayName: String,
        hasDirectConversation: Bool,
        canBlock: Bool,
        isBlocked: Bool
    ) -> some View {
        ThemedCard {
            VStack(spacing: 0) {
                if hasDirectConversation, convPeerID != nil {
                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "trash")
                                .font(.bitchatSystem(size: 14, weight: .medium))
                                .frame(width: 22)
                            Text(String(localized: "content.clear.confirm_action", defaultValue: "Clear Chat", comment: "Action to clear messages in this conversation"))
                                .bitchatFont(size: 14, weight: .medium)
                            Spacer()
                        }
                        .foregroundColor(.red)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if canBlock {
                        Divider().background(palette.divider).padding(.vertical, 6)
                    }
                }

                if canBlock {
                    Button(role: isBlocked ? nil : .destructive) {
                        if isBlocked {
                            privateConversationModel.toggleBlock(
                                for: peerID,
                                displayName: displayName,
                                target: actions.blockTarget
                            )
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
                                    ? String(localized: "contact.detail.unblock", defaultValue: "Unblock Contact", comment: "Action to unblock a blocked contact")
                                    : String(localized: "contact.detail.block", defaultValue: "Block Contact", comment: "Action to block a contact")
                            )
                            .bitchatFont(size: 14, weight: .medium)
                            Spacer()
                        }
                        .foregroundColor(isBlocked ? palette.accent : .red)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Helpers

    func reachabilityBadge(for availability: ContactAvailability) -> (icon: String, color: Color, label: String) {
        switch availability {
        case .bluetoothConnected:
            return ("dot.radiowaves.left.and.right", palette.accentBlue, String(localized: "inbox.status.nearby_ble", defaultValue: "Nearby over Bluetooth", comment: "Reachability status"))
        case .meshReachable:
            return ("point.3.filled.connected.trianglepath.dotted", palette.accentBlue, String(localized: "inbox.status.mesh_relayed", defaultValue: "Reachable on mesh", comment: "Reachability status"))
        case .nostrAvailable:
            return ("globe", .purple, String(localized: "content.accessibility.available_nostr", defaultValue: "Available via Nostr", comment: "Reachability status"))
        case .nostrQueued:
            return ("clock.arrow.circlepath", .purple.opacity(0.85), String(localized: "content.private.transport.group_nostr_queued", defaultValue: "Encrypted · Queued for Nostr relay", comment: "Queued Nostr status"))
        case .bridged:
            return ("network", Color.cyan, String(localized: "bridge_people.section_title", defaultValue: "across the bridge", comment: "Reachability status for a bridged peer"))
        case .offline:
            return ("antenna.radiowaves.left.and.right.slash", palette.secondary, String(localized: "mesh_peers.state.offline", defaultValue: "Offline", comment: "Reachability status"))
        }
    }

    private func abbreviatedNpub(_ npub: String) -> String {
        guard npub.count > 20 else { return npub }
        return "\(npub.prefix(12))…\(npub.suffix(6))"
    }

    private func formattedFingerprint(_ fingerprint: String) -> String {
        let upper = fingerprint.uppercased()
        var formatted = ""
        for (index, char) in upper.enumerated() {
            if index > 0 && index % 4 == 0 {
                formatted += (index % 16 == 0) ? "\n" : " "
            }
            formatted.append(char)
        }
        return formatted
    }

    func commitAlias() {
        let state = verificationModel.fingerprintPresentation(for: peerID)
        guard state.canEditLocalAlias, didLoadAlias else { return }
        let current = state.localPetname ?? ""
        let trimmed = aliasDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != current else { return }
        verificationModel.setLocalPetname(trimmed.isEmpty ? nil : trimmed, for: peerID)
    }
}

private struct ContactMediaThumbnail: View {
    @Environment(\.openImagePreview) private var openImagePreview
    let url: URL

    #if os(iOS)
    @State private var image: UIImage?
    #else
    @State private var image: NSImage?
    #endif

    var body: some View {
        Button {
            openImagePreview(url)
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.secondary.opacity(0.15))
                if let image {
                    Image(platformImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "photo")
                        .font(.bitchatSystem(size: 16))
                        .foregroundColor(.secondary)
                }
            }
            .frame(width: 68, height: 68)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "media.image.accessibility.preview", defaultValue: "Shared photo", comment: "Accessibility label for a shared photo thumbnail"))
        .task(id: url) {
            let thumbSize = ImageDownsampler.contactThumbnailMaxPixelSize
            if let cached = ImageDownsampler.cachedImage(for: url, maxPixelSize: thumbSize) {
                image = cached
                return
            }
            let targetURL = url
            let loaded = await Task.detached(priority: .userInitiated) {
                ImageDownsampler.loadDownsampledImage(from: targetURL, maxPixelSize: thumbSize)
            }.value
            if !Task.isCancelled, let loaded {
                image = loaded
            }
        }
    }
}
