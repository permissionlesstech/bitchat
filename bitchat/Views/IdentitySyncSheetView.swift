//
// IdentitySyncSheetView.swift
// bitchat
//
// Settings sheet for Identity Recovery Backup and Mac ↔ iPhone Device Linking:
// - Export passphrase-encrypted identity kit (Noise + Ed25519 + Nostr + contacts + groups)
// - Restore identity from an encrypted backup
// - Link another device (Mac or iPhone) using a 5-minute link code + 24-character pairing code
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

struct IdentitySyncSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @ThemedPalette private var palette
    private let linkingService: DeviceLinkingService

    let currentNickname: String
    let groupStore: GroupStore
    let onNicknameRestored: (String) -> Void
    let onIdentityReloaded: (NostrIdentity?, Bool) -> Void
    let onLinkedDevicesChanged: (() -> Void)?

    @State private var backupPassphrase = ""
    @State private var generatedBackup: String?
    @State private var restoreBackupInput = ""
    @State private var restorePassphrase = ""
    @State private var activeOffer: DeviceLinkOffer?
    @State private var incomingLinkCode = ""
    @State private var incomingLinkPin = ""
    @State private var statusBanner: String?
    @State private var errorBanner: String?
    @State private var isWorking = false
    @State private var cryptoTask: Task<Void, Never>?
    @State private var pendingConfirmation: PendingDestructiveAction?

    init(
        currentNickname: String,
        groupStore: GroupStore,
        linkingService: DeviceLinkingService = .shared,
        onNicknameRestored: @escaping (String) -> Void,
        onIdentityReloaded: @escaping (NostrIdentity?, Bool) -> Void,
        onLinkedDevicesChanged: (() -> Void)? = nil
    ) {
        self.currentNickname = currentNickname
        self.groupStore = groupStore
        self.linkingService = linkingService
        self.onNicknameRestored = onNicknameRestored
        self.onIdentityReloaded = onIdentityReloaded
        self.onLinkedDevicesChanged = onLinkedDevicesChanged
    }

    @MainActor
    @discardableResult
    static func confirmPendingOffer(
        id offerID: String?,
        linkingService: DeviceLinkingService = .shared,
        conversationModel: PrivateConversationModel? = nil,
        onLinkedDevicesChanged: (() -> Void)? = nil
    ) -> Bool {
        let confirmed: Bool
        if let offerID {
            confirmed = linkingService.confirmLinkOffer(id: offerID)
        } else {
            confirmed = linkingService.confirmOldestPendingOffer()
        }
        if confirmed {
            _ = conversationModel?.refreshMultiDeviceSelfCopySync()
            onLinkedDevicesChanged?()
        }
        return confirmed
    }

    @MainActor
    static func restoreOutcomeBanners(
        favoritesPersistenceBlocked: Bool,
        isDeviceLink: Bool
    ) -> (status: String?, warning: String?) {
        if favoritesPersistenceBlocked {
            return (
                nil,
                isDeviceLink
                    ? "Device linked. Imported favorites haven't been saved to this device. Keep your primary device."
                    : "Identity restored. Imported favorites haven't been saved to this device. Keep your backup."
            )
        }
        let success = isDeviceLink
            ? String(localized: "identity.link.success", defaultValue: "Device linked! Shared keys and groups restored.", comment: "Confirmation after linking a secondary device")
            : String(localized: "identity.backup.restored", defaultValue: "Identity, contacts, and groups restored!", comment: "Confirmation after restoring an encrypted identity backup")
        return (success, nil)
    }

    private enum PendingDestructiveAction: Equatable {
        case adoptLinkedIdentity
        case restoreBackup
        case unlinkDevice(LinkedDeviceRecord)
    }

    var body: some View {
        VStack(spacing: 0) {
            ThemedSheetHeader(
                title: String(localized: "identity.sync.title", defaultValue: "Backup & Linked Devices", comment: "Title of the Identity Backup and Mac/iPhone Linking sheet"),
                subtitle: String(localized: "identity.sync.subtitle", defaultValue: "Keep your keys, contacts, and groups across devices.", comment: "Subtitle of the Identity Backup and Linking sheet"),
                onClose: { dismiss() }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let statusBanner {
                        banner(text: statusBanner, tint: palette.accent)
                    }
                    if let errorBanner {
                        banner(text: errorBanner, tint: .orange)
                    }
                    deviceLinkingCard
                    if !linkingService.linkedDevices.isEmpty {
                        linkedDevicesListCard
                    }
                    exportBackupCard
                    restoreBackupCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .themedSheetBackground()
        .foregroundColor(palette.primary)
        .privacySensitiveSurface()
        .onDisappear {
            cryptoTask?.cancel()
            cryptoTask = nil
            isWorking = false
        }
        .alert(
            confirmationTitle(for: pendingConfirmation),
            isPresented: Binding(
                get: { pendingConfirmation != nil },
                set: { isPresented in
                    if !isPresented {
                        pendingConfirmation = nil
                    }
                }
            ),
            presenting: pendingConfirmation
        ) { action in
            Button(role: .destructive) {
                pendingConfirmation = nil
                switch action {
                case .adoptLinkedIdentity:
                    adoptLinkedIdentity()
                case .restoreBackup:
                    restoreEncryptedBackup()
                case .unlinkDevice(let device):
                    linkingService.removeLinkedDevice(id: device.id)
                    onLinkedDevicesChanged?()
                }
            } label: {
                confirmationActionLabel(for: action)
            }
            Button(String(localized: "common.cancel"), role: .cancel) {
                pendingConfirmation = nil
            }
        } message: { action in
            Text(verbatim: confirmationMessage(for: action))
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 580)
        #endif
    }

    private func confirmationTitle(for action: PendingDestructiveAction?) -> String {
        switch action {
        case .adoptLinkedIdentity:
            return String(
                localized: "identity.link.replace_title",
                defaultValue: "Replace Local Identity?",
                comment: "Confirmation alert title before adopting a linked device identity"
            )
        case .restoreBackup:
            return String(
                localized: "identity.backup.overwrite_title",
                defaultValue: "Overwrite Local Identity?",
                comment: "Confirmation alert title before restoring an identity backup"
            )
        case .unlinkDevice(let device):
            return String(
                format: String(
                    localized: "identity.unlink.title",
                    defaultValue: "Unlink %@?",
                    comment: "Confirmation alert title before removing a linked device"
                ),
                locale: .current,
                device.name
            )
        case .none:
            return ""
        }
    }

    @ViewBuilder
    private func confirmationActionLabel(for action: PendingDestructiveAction) -> some View {
        switch action {
        case .adoptLinkedIdentity:
            Text(String(localized: "identity.link.adopt", defaultValue: "Link This Device", comment: "Button to adopt the linked identity on this secondary device"))
        case .restoreBackup:
            Text(String(localized: "identity.backup.restore_button", defaultValue: "Restore Identity", comment: "Button to decrypt and restore an identity backup"))
        case .unlinkDevice:
            Text(String(localized: "groups.action.remove", defaultValue: "Remove", comment: "Remove linked device"))
        }
    }

    private func confirmationMessage(for action: PendingDestructiveAction) -> String {
        switch action {
        case .adoptLinkedIdentity:
            return String(
                localized: "identity.link.replace_message",
                defaultValue: "Linking this device will overwrite your current local identity keys, contacts, and groups with the primary device's identity. This cannot be undone.",
                comment: "Confirmation alert body before adopting a linked identity"
            )
        case .restoreBackup:
            return String(
                localized: "identity.backup.overwrite_message",
                defaultValue: "Restoring from backup will overwrite your current local identity keys, contacts, and groups on this device. This cannot be undone.",
                comment: "Confirmation alert body before restoring an identity backup"
            )
        case .unlinkDevice(let device):
            return String(
                format: String(
                    localized: "identity.unlink.message",
                    defaultValue: "Remove %1$@ (%2$@) from your linked devices list? Multi-device sync copies will stop if no other linked devices remain.",
                    comment: "Confirmation alert body before unlinking a device"
                ),
                locale: .current,
                device.name,
                device.platform
            )
        }
    }

    private var deviceLinkingCard: some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(localized: "identity.link.title", defaultValue: "Link Mac or iPhone", comment: "Section header for linking another device to the same BitChat identity"))
                    .bitchatFont(size: 14, weight: .semibold)
                Text(String(localized: "identity.link.description", defaultValue: "Share your Noise, Ed25519, and Nostr keys with your other device and sync Nostr DMs via NIP-17 self-copies.", comment: "Description of Mac/iPhone device linking"))
                    .bitchatFont(size: 11)
                    .foregroundColor(palette.secondary)

                Button {
                    generateLinkOffer()
                } label: {
                    Text(String(localized: "identity.link.generate", defaultValue: "Generate 5-Minute Link Code", comment: "Button to generate a short-lived device link code and PIN"))
                        .bitchatFont(size: 12, weight: .semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(palette.accent)
                        .foregroundColor(palette.accentForeground)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(isWorking)

                if activeOffer != nil || linkingService.hasPendingLinkOffer {
                    VStack(alignment: .leading, spacing: 8) {
                        if let offer = activeOffer {
                            Text(verbatim: offer.pin)
                                .font(.bitchatSystem(size: 13, weight: .bold, design: .monospaced))
                                .foregroundColor(palette.accent)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            Button {
                                ClipboardHelper.copy(offer.codeURL.absoluteString)
                                statusBanner = String(localized: "identity.link.copied", defaultValue: "Link code copied — expires in 5 minutes", comment: "Confirmation after copying a device link code")
                            } label: {
                                Label(
                                    String(localized: "identity.link.copy_code", defaultValue: "Copy Link Code", comment: "Button to copy the generated device link code"),
                                    systemImage: "doc.on.doc"
                                )
                                .bitchatFont(size: 12, weight: .semibold)
                                .foregroundColor(palette.accentBlue)
                            }
                            .buttonStyle(.plain)
                        }

                        Text(String(
                            localized: "identity.link.confirm_hint",
                            defaultValue: "After the other device finishes linking, confirm below to turn on multi-device message sync immediately.",
                            comment: "Hint explaining how to confirm a linked device offer"
                        ))
                            .bitchatFont(size: 11)
                            .foregroundColor(palette.secondary)

                        Button {
                            confirmActiveLinkOffer()
                        } label: {
                            Text(String(
                                localized: "identity.link.confirm_button",
                                defaultValue: "Confirm Linked Device",
                                comment: "Button to confirm a linked device and activate multi-device sync"
                            ))
                                .bitchatFont(size: 12, weight: .semibold)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(palette.accent)
                                .foregroundColor(palette.accentForeground)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .disabled(isWorking)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.accent.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }

                Divider().background(palette.divider)

                TextField(
                    String(localized: "identity.link.code_placeholder", defaultValue: "Paste bitchat://link… code from primary device", comment: "Placeholder for pasting a device link code"),
                    text: $incomingLinkCode
                )
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled(true)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif

                TextField(
                    String(localized: "identity.link.pin_placeholder", defaultValue: "Pairing code from primary device", comment: "Placeholder for entering the device linking pairing code"),
                    text: $incomingLinkPin
                )
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled(true)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif

                Button {
                    pendingConfirmation = .adoptLinkedIdentity
                } label: {
                    Text(String(localized: "identity.link.adopt", defaultValue: "Link This Device", comment: "Button to adopt the linked identity on this secondary device"))
                        .bitchatFont(size: 12, weight: .semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(palette.accent)
                        .foregroundColor(palette.accentForeground)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(
                    isWorking
                        || incomingLinkCode.isEmpty
                        || DeviceLinkingService.normalizePairingSecret(incomingLinkPin).count < DeviceLinkingService.pairingSecretCharacterCount
                )
            }
        }
    }

    private var linkedDevicesListCard: some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "identity.link.devices_header", defaultValue: "Linked Devices", comment: "Header for the list of linked devices"))
                    .bitchatFont(size: 13, weight: .semibold)

                ForEach(linkingService.linkedDevices) { device in
                    HStack {
                        Image(systemName: device.platform == "macOS" ? "laptopcomputer" : "iphone")
                            .foregroundColor(palette.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: device.name)
                                .bitchatFont(size: 12, weight: .semibold)
                            Text(verbatim: device.platform)
                                .bitchatFont(size: 10)
                                .foregroundColor(palette.secondary)
                        }
                        Spacer()
                        Button {
                            pendingConfirmation = .unlinkDevice(device)
                        } label: {
                            Image(systemName: "trash")
                                .foregroundColor(.red)
                        }
                        .buttonStyle(.plain)
                        .disabled(isWorking)
                        .accessibilityLabel(String(localized: "groups.action.remove", defaultValue: "Remove", comment: "Remove linked device"))
                    }
                }
            }
        }
    }

    private var exportBackupCard: some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(localized: "identity.backup.export_title", defaultValue: "Encrypted Recovery Backup", comment: "Section title for exporting an encrypted identity backup"))
                    .bitchatFont(size: 14, weight: .semibold)

                SecureField(
                    String(localized: "identity.backup.passphrase_placeholder", defaultValue: "Passphrase (8+ characters)", comment: "Placeholder for backup encryption passphrase"),
                    text: $backupPassphrase
                )
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled(true)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif

                Button {
                    exportEncryptedBackup()
                } label: {
                    HStack(spacing: 8) {
                        if isWorking {
                            ProgressView()
                                .controlSize(.small)
                                .tint(palette.accentForeground)
                        }
                        Text(String(localized: "identity.backup.export_button", defaultValue: "Create & Copy Backup", comment: "Button to generate and copy an encrypted identity backup"))
                            .bitchatFont(size: 12, weight: .semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(palette.accent)
                    .foregroundColor(palette.accentForeground)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(isWorking || backupPassphrase.count < IdentityRecoveryKit.minPassphraseLength)

                if let generatedBackup {
                    Text(verbatim: String(generatedBackup.prefix(36)) + "…")
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.secondary)
                }
            }
        }
    }

    private var restoreBackupCard: some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(localized: "identity.backup.restore_title", defaultValue: "Restore from Backup", comment: "Section title for restoring an identity from an encrypted backup"))
                    .bitchatFont(size: 14, weight: .semibold)

                TextField(
                    String(localized: "identity.backup.paste_placeholder", defaultValue: "Paste bitchat-backup-v1:…", comment: "Placeholder for pasting an encrypted backup string"),
                    text: $restoreBackupInput
                )
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled(true)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif

                SecureField(
                    String(localized: "identity.backup.passphrase_placeholder", defaultValue: "Passphrase (8+ characters)", comment: "Placeholder for backup encryption passphrase"),
                    text: $restorePassphrase
                )
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled(true)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif

                Button {
                    pendingConfirmation = .restoreBackup
                } label: {
                    HStack(spacing: 8) {
                        if isWorking {
                            ProgressView()
                                .controlSize(.small)
                                .tint(palette.accentForeground)
                        }
                        Text(String(localized: "identity.backup.restore_button", defaultValue: "Restore Identity", comment: "Button to decrypt and restore an identity backup"))
                            .bitchatFont(size: 12, weight: .semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(palette.accent)
                    .foregroundColor(palette.accentForeground)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(isWorking || restoreBackupInput.isEmpty || restorePassphrase.isEmpty)
            }
        }
    }

    private func banner(text: String, tint: Color) -> some View {
        Text(verbatim: text)
            .bitchatFont(size: 12, weight: .medium)
            .foregroundColor(tint)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tint.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func generateLinkOffer() {
        errorBanner = nil
        statusBanner = nil
        do {
            let snapshot = try IdentityRecoveryKit.snapshotCurrentIdentity(
                nickname: currentNickname,
                groupStore: groupStore
            )
            let offer = try linkingService.createLinkOffer(
                payload: snapshot,
                sourceDeviceName: DeviceLinkingService.defaultDeviceName
            )
            activeOffer = offer
            ClipboardHelper.copy(offer.codeURL.absoluteString)
            statusBanner = String(localized: "identity.link.copied", defaultValue: "Link code copied — expires in 5 minutes", comment: "Confirmation after copying a device link code")
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func confirmActiveLinkOffer() {
        errorBanner = nil
        statusBanner = nil
        let confirmed = Self.confirmPendingOffer(
            id: activeOffer?.id,
            linkingService: linkingService,
            onLinkedDevicesChanged: onLinkedDevicesChanged
        )
        activeOffer = nil
        if confirmed {
            statusBanner = "Linked device confirmed — multi-device message sync enabled."
        } else {
            errorBanner = DeviceLinkError.expired.localizedDescription
        }
    }

    private func adoptLinkedIdentity() {
        errorBanner = nil
        statusBanner = nil
        do {
            let (payload, source) = try linkingService.openLinkCode(incomingLinkCode, pin: incomingLinkPin)
            var didReplaceIdentity = false
            var favoritesPersistenceBlocked = false
            let previousNostrIdentity = try IdentityRecoveryKit.restore(
                payload: payload,
                groupStore: groupStore,
                onNicknameRestored: onNicknameRestored,
                onDidReplaceIdentity: { didReplaceIdentity = $0 },
                onFavoritesPersistenceBlocked: { favoritesPersistenceBlocked = true }
            )
            linkingService.addLinkedDevice(source)
            onIdentityReloaded(previousNostrIdentity, didReplaceIdentity)
            incomingLinkCode = ""
            incomingLinkPin = ""
            let outcome = Self.restoreOutcomeBanners(
                favoritesPersistenceBlocked: favoritesPersistenceBlocked,
                isDeviceLink: true
            )
            statusBanner = outcome.status
            errorBanner = outcome.warning
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func exportEncryptedBackup() {
        guard !isWorking else { return }
        errorBanner = nil
        statusBanner = nil
        let passphrase = backupPassphrase
        let snapshot: IdentityBackupPayload
        do {
            snapshot = try IdentityRecoveryKit.snapshotCurrentIdentity(
                nickname: currentNickname,
                groupStore: groupStore
            )
        } catch {
            errorBanner = error.localizedDescription
            return
        }

        isWorking = true
        cryptoTask?.cancel()
        cryptoTask = Task { @MainActor in
            defer {
                isWorking = false
                cryptoTask = nil
            }
            do {
                let sealed = try await Task.detached(priority: .userInitiated) {
                    try IdentityRecoveryKit.seal(payload: snapshot, passphrase: passphrase)
                }.value
                guard !Task.isCancelled else { return }
                generatedBackup = sealed
                backupPassphrase = ""
                ClipboardHelper.copy(sealed)
                statusBanner = String(localized: "identity.backup.copied", defaultValue: "Encrypted backup copied — store it somewhere safe", comment: "Confirmation after exporting and copying an encrypted backup")
            } catch {
                guard !Task.isCancelled else { return }
                errorBanner = error.localizedDescription
            }
        }
    }

    private func restoreEncryptedBackup() {
        guard !isWorking else { return }
        errorBanner = nil
        statusBanner = nil
        let encoded = restoreBackupInput
        let passphrase = restorePassphrase
        isWorking = true
        cryptoTask?.cancel()
        cryptoTask = Task { @MainActor in
            defer {
                isWorking = false
                cryptoTask = nil
            }
            do {
                let payload = try await Task.detached(priority: .userInitiated) {
                    try IdentityRecoveryKit.open(encoded: encoded, passphrase: passphrase)
                }.value
                guard !Task.isCancelled else { return }
                var didReplaceIdentity = false
                var favoritesPersistenceBlocked = false
                let previousNostrIdentity = try IdentityRecoveryKit.restore(
                    payload: payload,
                    groupStore: groupStore,
                    onNicknameRestored: onNicknameRestored,
                    onDidReplaceIdentity: { didReplaceIdentity = $0 },
                    onFavoritesPersistenceBlocked: { favoritesPersistenceBlocked = true }
                )
                onIdentityReloaded(previousNostrIdentity, didReplaceIdentity)
                restoreBackupInput = ""
                restorePassphrase = ""
                let outcome = Self.restoreOutcomeBanners(
                    favoritesPersistenceBlocked: favoritesPersistenceBlocked,
                    isDeviceLink: false
                )
                statusBanner = outcome.status
                errorBanner = outcome.warning
            } catch {
                guard !Task.isCancelled else { return }
                errorBanner = error.localizedDescription
            }
        }
    }
}
