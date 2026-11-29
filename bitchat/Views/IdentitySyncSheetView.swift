//
// IdentitySyncSheetView.swift
// bitchat
//
// Settings sheet for Identity Recovery Backup and Mac ↔ iPhone Device Linking:
// - Export passphrase-encrypted identity kit (Noise + Ed25519 + Nostr + contacts + groups)
// - Restore identity from an encrypted backup
// - Link another device (Mac or iPhone) using a 5-minute 6-digit PIN + link code
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

struct IdentitySyncSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @ThemedPalette private var palette
    @ObservedObject private var linkingService = DeviceLinkingService.shared

    let currentNickname: String
    let groupStore: GroupStore
    let onNicknameRestored: (String) -> Void
    let onIdentityReloaded: (NostrIdentity?) -> Void

    @State private var backupPassphrase = ""
    @State private var generatedBackup: String?
    @State private var restoreBackupInput = ""
    @State private var restorePassphrase = ""
    @State private var activeOffer: DeviceLinkOffer?
    @State private var incomingLinkCode = ""
    @State private var incomingLinkPin = ""
    @State private var statusBanner: String?
    @State private var errorBanner: String?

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
        }
        .themedSheetBackground()
        .foregroundColor(palette.primary)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 580)
        #endif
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
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)

                if let offer = activeOffer {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: offer.pin)
                            .font(.system(size: 13, weight: .bold, design: .monospaced))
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

                TextField(
                    String(localized: "identity.link.pin_placeholder", defaultValue: "Pairing code from primary device", comment: "Placeholder for entering the device linking pairing code"),
                    text: $incomingLinkPin
                )
                .textFieldStyle(.roundedBorder)

                Button {
                    adoptLinkedIdentity()
                } label: {
                    Text(String(localized: "identity.link.adopt", defaultValue: "Link This Device", comment: "Button to adopt the linked identity on this secondary device"))
                        .bitchatFont(size: 12, weight: .semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(palette.accentBlue)
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(
                    incomingLinkCode.isEmpty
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
                            linkingService.removeLinkedDevice(id: device.id)
                        } label: {
                            Image(systemName: "trash")
                                .foregroundColor(.red)
                        }
                        .buttonStyle(.plain)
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

                Button {
                    exportEncryptedBackup()
                } label: {
                    Text(String(localized: "identity.backup.export_button", defaultValue: "Create & Copy Backup", comment: "Button to generate and copy an encrypted identity backup"))
                        .bitchatFont(size: 12, weight: .semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(palette.accent)
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(backupPassphrase.count < IdentityRecoveryKit.minPassphraseLength)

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

                SecureField(
                    String(localized: "identity.backup.passphrase_placeholder", defaultValue: "Passphrase (8+ characters)", comment: "Placeholder for backup encryption passphrase"),
                    text: $restorePassphrase
                )
                .textFieldStyle(.roundedBorder)

                Button {
                    restoreEncryptedBackup()
                } label: {
                    Text(String(localized: "identity.backup.restore_button", defaultValue: "Restore Identity", comment: "Button to decrypt and restore an identity backup"))
                        .bitchatFont(size: 12, weight: .semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(palette.accentBlue)
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(restoreBackupInput.isEmpty || restorePassphrase.isEmpty)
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

    private func adoptLinkedIdentity() {
        errorBanner = nil
        statusBanner = nil
        do {
            let (payload, source) = try linkingService.openLinkCode(incomingLinkCode, pin: incomingLinkPin)
            let previousNostrIdentity = try IdentityRecoveryKit.restore(
                payload: payload,
                groupStore: groupStore,
                onNicknameRestored: onNicknameRestored
            )
            linkingService.addLinkedDevice(source)
            onIdentityReloaded(previousNostrIdentity)
            incomingLinkCode = ""
            incomingLinkPin = ""
            statusBanner = String(localized: "identity.link.success", defaultValue: "Device linked! Shared keys and groups restored.", comment: "Confirmation after linking a secondary device")
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func exportEncryptedBackup() {
        errorBanner = nil
        statusBanner = nil
        do {
            let snapshot = try IdentityRecoveryKit.snapshotCurrentIdentity(
                nickname: currentNickname,
                groupStore: groupStore
            )
            let sealed = try IdentityRecoveryKit.seal(payload: snapshot, passphrase: backupPassphrase)
            generatedBackup = sealed
            backupPassphrase = ""
            ClipboardHelper.copy(sealed)
            statusBanner = String(localized: "identity.backup.copied", defaultValue: "Encrypted backup copied — store it somewhere safe", comment: "Confirmation after exporting and copying an encrypted backup")
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func restoreEncryptedBackup() {
        errorBanner = nil
        statusBanner = nil
        do {
            let payload = try IdentityRecoveryKit.open(encoded: restoreBackupInput, passphrase: restorePassphrase)
            let previousNostrIdentity = try IdentityRecoveryKit.restore(
                payload: payload,
                groupStore: groupStore,
                onNicknameRestored: onNicknameRestored
            )
            onIdentityReloaded(previousNostrIdentity)
            restoreBackupInput = ""
            restorePassphrase = ""
            statusBanner = String(localized: "identity.backup.restored", defaultValue: "Identity, contacts, and groups restored!", comment: "Confirmation after restoring an encrypted identity backup")
        } catch {
            errorBanner = error.localizedDescription
        }
    }
}
