//
// AppInfoSettingsPane.swift
// bitchat
//

import SwiftUI
#if DEBUG
import BitLogger
#endif

extension AppInfoView {
    // MARK: - Settings pane

    @ViewBuilder
    var settingsContent: some View {
        VStack(alignment: .leading, spacing: 20) {
            // 1. Profile
            if let nicknameBinding {
                VStack(alignment: .leading, spacing: 8) {
                    SectionHeader(verbatim: String(localized: "app_info.settings.profile.title", defaultValue: "PROFILE", comment: "Section header for display nickname in settings"))

                    settingsCard {
                        HStack(spacing: 8) {
                            Image(systemName: "person.circle.fill")
                                .font(.bitchatSystem(size: 20))
                                .foregroundColor(palette.accent)
                            Text(verbatim: "@")
                                .bitchatFont(size: 15, weight: .semibold)
                                .foregroundColor(secondaryTextColor)
                            TextField(
                                String(localized: "content.input.nickname_placeholder", defaultValue: "Nickname", comment: "Placeholder in the settings field where the user edits their nickname"),
                                text: nicknameBinding
                            )
                                .textFieldStyle(.plain)
                                .bitchatFont(size: 15, weight: .medium)
                                .foregroundColor(textColor)
                                .autocorrectionDisabled(true)
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                                .onSubmit { onCommitNickname?() }
                                .accessibilityIdentifier("bitchat.settings.nickname_input")
                        }
                        Text(String(localized: "app_info.settings.profile.subtitle", defaultValue: "Your display name in chats, nearby mesh, and invite links.", comment: "Caption under nickname field in settings"))
                            .bitchatFont(size: 11)
                            .foregroundColor(secondaryTextColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            // 2. Privacy & Mode (grouped cleanly in one cohesive section)
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(verbatim: String(localized: "app_info.settings.privacy_mode.title", defaultValue: "PRIVACY & MODE", comment: "Section header for Everyday vs Stealth privacy mode"))

                settingsCard {
                    Picker(
                        String(localized: "app_info.settings.privacy_mode.picker", defaultValue: "Privacy Mode", comment: "Picker label for Everyday vs Stealth mode"),
                        selection: Binding(
                            get: { privacyMode },
                            set: { newMode in
                                if Self.requiresHistoryClearConfirmation(
                                    currentMode: privacyMode,
                                    targetMode: newMode,
                                    persistPrivateHistory: persistPrivateHistory
                                ) {
                                    pendingHistoryClearAction = .switchToStealth
                                } else {
                                    applyPrivacyMode(newMode)
                                }
                            }
                        )
                    ) {
                        Text(String(localized: "app_info.settings.privacy_mode.everyday", defaultValue: "Everyday", comment: "Everyday mode option")).tag(PrivacyMode.everyday)
                        Text(String(localized: "app_info.settings.privacy_mode.stealth", defaultValue: "Stealth", comment: "Stealth mode option")).tag(PrivacyMode.stealth)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityIdentifier("bitchat.settings.privacy_mode")

                    Text(
                        privacyMode == .everyday
                            ? String(localized: "app_info.settings.privacy_mode.everyday_desc", defaultValue: "Encrypted local chat history, background notifications, and customizable privacy controls.", comment: "Description of Everyday mode")
                            : String(localized: "app_info.settings.privacy_mode.stealth_desc", defaultValue: "RAM-only chats cleared on close, enforced Tor, no push wake-ups, hidden lock-screen previews, and triple-tap panic wipe.", comment: "Description of Stealth mode")
                    )
                    .bitchatFont(size: 11)
                    .foregroundColor(secondaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)

                    Divider().opacity(0.35)

                    settingToggle(
                        title: Text(String(localized: "app_info.settings.history.title", defaultValue: "Save Encrypted Chat History", comment: "Title of the setting that enables encrypted local persistence for private DMs and groups")),
                        subtitle: Text(String(localized: "app_info.settings.history.subtitle", defaultValue: "Keeps private DMs and groups across restarts using a device Keychain key.", comment: "Subtitle explaining encrypted local chat history")),
                        isOn: Binding(
                            get: { persistPrivateHistory && privacyMode == .everyday },
                            set: { newValue in
                                if Self.requiresHistoryClearConfirmationForToggle(
                                    currentlyPersisting: persistPrivateHistory,
                                    newValue: newValue
                                ) {
                                    pendingHistoryClearAction = .disableHistoryPersistence
                                } else {
                                    applyPersistPrivateHistory(newValue)
                                }
                            }
                        )
                    )
                    .disabled(privacyMode == .stealth)
                    .accessibilityIdentifier("bitchat.settings.save_history")

                    Divider().opacity(0.35)

                    settingToggle(
                        title: Text(String(localized: "app_info.settings.read_receipts.title", defaultValue: "Send Read Receipts", comment: "Title of the setting that controls whether private message read receipts are sent")),
                        subtitle: Text(String(localized: "app_info.settings.read_receipts.subtitle", defaultValue: "Shows contacts when you've viewed their messages.", comment: "Subtitle explaining the read receipts toggle")),
                        isOn: Binding(
                            get: { sendReadReceipts && privacyMode == .everyday },
                            set: { newValue in
                                sendReadReceipts = newValue
                                PrivacyModeSettings.setSendReadReceipts(newValue)
                            }
                        )
                    )
                    .disabled(privacyMode == .stealth)
                    .accessibilityIdentifier("bitchat.settings.read_receipts")

                    Divider().opacity(0.35)

                    let previewsForcedOn = privacyMode == .stealth || !persistPrivateHistory
                    settingToggle(
                        title: Text(verbatim: Strings.Settings.hidePreviewsTitle),
                        subtitle: Text(verbatim: Strings.Settings.hidePreviewsSubtitle),
                        isOn: Binding(
                            get: { hideMessagePreviews || previewsForcedOn },
                            set: { newValue in
                                hideMessagePreviews = newValue
                                NotificationPrivacySettings.hideMessagePreviews = newValue
                                PushNotificationExtensionBridge.syncHideMessagePreviews(newValue)
                            }
                        )
                    )
                    .disabled(previewsForcedOn)
                    .accessibilityIdentifier("bitchat.settings.hide_previews")
                    if privacyMode != .stealth && !persistPrivateHistory {
                        Text(verbatim: Strings.Settings.ramOnlyAlwaysOnNote)
                            .bitchatFont(size: 11)
                            .foregroundColor(secondaryTextColor)
                    }

                    #if os(iOS)
                    Divider().opacity(0.35)

                    let forcedOn = privacyMode == .stealth || !persistPrivateHistory
                    settingToggle(
                        title: Text(verbatim: Strings.Settings.hideAppSwitcherTitle),
                        subtitle: Text(verbatim: Strings.Settings.hideAppSwitcherSubtitle),
                        isOn: Binding(
                            get: { hideAppSwitcherScreen || forcedOn },
                            set: { newValue in
                                hideAppSwitcherScreen = newValue
                                PrivacyModeSettings.setHideAppSwitcherScreen(newValue)
                            }
                        )
                    )
                    .disabled(forcedOn)
                    .accessibilityIdentifier("bitchat.settings.hide_app_switcher")
                    if privacyMode != .stealth && !persistPrivateHistory {
                        Text(verbatim: Strings.Settings.ramOnlyAlwaysOnNote)
                            .bitchatFont(size: 11)
                            .foregroundColor(secondaryTextColor)
                    }
                    #endif

                    Divider().opacity(0.35)

                    settingToggle(
                        title: Text(Strings.Settings.torTitle),
                        subtitle: Text(verbatim: Strings.Settings.torSubtitle),
                        isOn: torToggleBinding
                    )
                    .disabled(privacyMode == .stealth)
                    .accessibilityIdentifier("bitchat.settings.tor")
                    .alert(
                        Strings.Settings.torDisableConfirmTitle,
                        isPresented: $showDisableTorConfirmation
                    ) {
                        Button(Strings.Settings.torDisableConfirmAction, role: .destructive) {
                            locationChannelsModel.setUserTorEnabled(false)
                        }
                        Button(Strings.Settings.torDisableConfirmCancel, role: .cancel) {}
                    } message: {
                        Text(verbatim: Strings.Settings.torDisableConfirmMessage)
                    }
                    if privacyMode == .stealth {
                        Text(verbatim: Strings.Settings.stealthAlwaysOnNote)
                            .bitchatFont(size: 11)
                            .foregroundColor(secondaryTextColor)
                    } else if !locationChannelsModel.userTorEnabled {
                        Text(verbatim: Strings.Settings.torOffWarning)
                            .bitchatFont(size: 11)
                            .foregroundColor(palette.alertRed)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            #if os(iOS)
            // 3. Notifications (zero-config toggle; custom gateway URL lives in Advanced)
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(verbatim: String(localized: "app_info.settings.notifications.title", defaultValue: "NOTIFICATIONS", comment: "Section header for background push notifications"))

                settingsCard {
                    settingToggle(
                        title: Text(String(localized: "push.wakeup.title_friendly", defaultValue: "Background Notifications", comment: "Friendly settings toggle title for zero-config background push notifications")),
                        subtitle: Text(String(localized: "push.wakeup.subtitle_friendly", defaultValue: "Wake bitchat when private messages arrive while closed. End-to-end encrypted and decrypted only on your device.", comment: "Friendly settings toggle subtitle for background push notifications")),
                        isOn: Binding(
                            get: { pushWakeupEnabled && privacyMode == .everyday },
                            set: { newValue in
                                pushWakeupEnabled = newValue
                                Task {
                                    await pushWakeupService.configure(
                                        enabled: newValue,
                                        gatewayURL: PushWakeupSettings.effectiveGatewayURL()
                                    )
                                }
                            }
                        )
                    )
                    .disabled(privacyMode == .stealth)
                    .accessibilityIdentifier("bitchat.settings.push_notifications")

                    if privacyMode == .stealth {
                        Text(verbatim: Strings.Settings.stealthAutomaticallyOffNote)
                            .bitchatFont(size: 11)
                            .foregroundColor(secondaryTextColor)
                    } else if pushWakeupEnabled {
                        pushWakeupStatusLabel
                    }
                }
            }
            #endif

            // 4. Sync, Wallet & Appearance
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(verbatim: String(localized: "app_info.settings.essentials.title", defaultValue: "SYNC, WALLET & STYLE", comment: "Section header for device sync, pocket wallet, appearance, and language"))

                settingsCard {
                    if privateConversationModel != nil {
                        Button {
                            showIdentitySyncSheet = true
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "laptopcomputer.and.iphone")
                                    .font(.bitchatSystem(size: 16, weight: .semibold))
                                    .foregroundColor(palette.accent)
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(String(localized: "identity.sync.title", defaultValue: "Backup & Linked Devices", comment: "Title of the Identity Backup and Mac/iPhone Linking sheet"))
                                        .bitchatFont(size: 13, weight: .semibold)
                                        .foregroundColor(textColor)
                                    Text(String(localized: "identity.sync.subtitle", defaultValue: "Back up your keys or link your Mac and iPhone.", comment: "Subtitle of the Identity Backup and Linking sheet"))
                                        .bitchatFont(size: 11)
                                        .foregroundColor(secondaryTextColor)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.bitchatSystem(size: 11, weight: .semibold))
                                    .flipsForRightToLeftLayoutDirection(true)
                                    .foregroundColor(secondaryTextColor)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("bitchat.settings.identity_sync")

                        Divider().opacity(0.35)
                    }

                    Button {
                        showCashuWalletSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "bolt.circle.fill")
                                .font(.bitchatSystem(size: 17, weight: .semibold))
                                .foregroundColor(.orange)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(String(localized: "cashu.wallet.title", defaultValue: "Pocket Wallet", comment: "Title of the built-in offline Cashu ecash wallet sheet"))
                                    .bitchatFont(size: 13, weight: .semibold)
                                    .foregroundColor(textColor)
                                Text(verbatim: CashuWalletSheetView.formattedSpendableSummary(for: cashuWallet))
                                    .bitchatFont(size: 11)
                                    .foregroundColor(secondaryTextColor)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.bitchatSystem(size: 11, weight: .semibold))
                                .flipsForRightToLeftLayoutDirection(true)
                                .foregroundColor(secondaryTextColor)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("bitchat.settings.cashu_wallet")

                    Divider().opacity(0.35)

                    Button {
                        showTriBandRadioSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                                .font(.bitchatSystem(size: 16, weight: .semibold))
                                .foregroundColor(.cyan)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(String(
                                    localized: "tri_band.title",
                                    defaultValue: "Tri-Band Radio",
                                    comment: "Settings row and sheet title for Tri-Band Radio Fabric controls"
                                ))
                                    .bitchatFont(size: 13, weight: .semibold)
                                    .foregroundColor(textColor)
                                Text(verbatim: TriBandRadioSheetView.activeBandsSummary(for: triBandRadio))
                                    .bitchatFont(size: 11)
                                    .foregroundColor(secondaryTextColor)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.bitchatSystem(size: 11, weight: .semibold))
                                .flipsForRightToLeftLayoutDirection(true)
                                .foregroundColor(secondaryTextColor)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("bitchat.settings.tri_band_radio")

                    Divider().opacity(0.35)

                    HStack(spacing: 10) {
                        Image(systemName: "paintbrush.fill")
                            .font(.bitchatSystem(size: 15, weight: .semibold))
                            .foregroundColor(palette.accentBlue)
                            .frame(width: 24)
                        Text(Strings.appearanceTitle)
                            .bitchatFont(size: 13, weight: .semibold)
                            .foregroundColor(textColor)
                        Spacer()
                        ForEach(AppTheme.allCases) { theme in
                            Button {
                                appThemeRawValue = theme.rawValue
                            } label: {
                                Text(theme.displayNameKey)
                                    .bitchatFont(size: 12, weight: selectedTheme == theme ? .semibold : .regular)
                                    .foregroundColor(selectedTheme == theme ? palette.accent : secondaryTextColor)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(selectedTheme == theme ? palette.accent.opacity(0.15) : Color.clear)
                                    )
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selectedTheme == theme ? .isSelected : [])
                            .accessibilityIdentifier("bitchat.settings.theme.\(theme.rawValue)")
                        }
                    }

                    Divider().opacity(0.35)

                    Menu {
                        Button {
                            selectLanguage(nil)
                        } label: {
                            menuItemLabel(Strings.Settings.languageSystem, isSelected: languageOverride.isEmpty)
                        }
                        Divider()
                        ForEach(AppLanguageSettings.availableLanguages, id: \.self) { code in
                            Button {
                                selectLanguage(code)
                            } label: {
                                menuItemLabel(
                                    AppLanguageSettings.endonym(for: code),
                                    isSelected: languageOverride == code
                                )
                            }
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "globe")
                                .font(.bitchatSystem(size: 15, weight: .semibold))
                                .foregroundColor(.purple)
                                .frame(width: 24)
                            Text(Strings.Settings.languagePickerLabel)
                                .bitchatFont(size: 13, weight: .semibold)
                                .foregroundColor(textColor)
                            Spacer()
                            Text(languageOverride.isEmpty ? Strings.Settings.languageSystem : AppLanguageSettings.endonym(for: languageOverride))
                                .bitchatFont(size: 12)
                                .foregroundColor(palette.accent)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.bitchatSystem(size: 10))
                                .foregroundColor(secondaryTextColor)
                        }
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("bitchat.settings.language")

                    if showLanguageRestartNote {
                        Text(Strings.Settings.languageRestartNote)
                            .bitchatFont(size: 11)
                            .foregroundColor(secondaryTextColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .sheet(isPresented: $showCashuWalletSheet) {
                CashuWalletSheetView(wallet: cashuWallet)
            }
            .sheet(isPresented: $showTriBandRadioSheet) {
                TriBandRadioSheetView(coordinator: triBandRadio)
            }
            .sheet(isPresented: $showIdentitySyncSheet) {
                if let privateConversationModel {
                    IdentitySyncSheetView(
                        currentNickname: nicknameBinding?.wrappedValue ?? "",
                        groupStore: privateConversationModel.groupStore,
                        onNicknameRestored: { newNick in
                            nicknameBinding?.wrappedValue = newNick
                            onCommitNickname?()
                        },
                        onIdentityReloaded: { previousNostrIdentity, didReplaceIdentity in
                            privateConversationModel.reloadIdentityAfterRestore(
                                previousNostrIdentity: previousNostrIdentity,
                                didReplaceIdentity: didReplaceIdentity
                            )
                        }
                    )
                }
            }

            // 5. Voice & Walkie-Talkie
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(Strings.Voice.title)

                settingsCard {
                    settingToggle(
                        title: Text(String(localized: "app_info.voice.live.title")),
                        subtitle: Text(String(localized: "app_info.voice.live.description")),
                        isOn: Binding(
                            get: { pttPreferences.liveVoiceEnabled },
                            set: { pttPreferences.setLiveVoiceEnabled($0) }
                        )
                    )
                    .accessibilityIdentifier("bitchat.settings.voice.live")

                    Divider().opacity(0.35)

                    settingToggle(
                        title: Text(String(localized: "app_info.voice.public_autoplay.title", defaultValue: "Auto-play in Nearby (#mesh)", comment: "Settings toggle title for automatic speaker playback in public Nearby mesh")),
                        subtitle: Text(String(localized: "app_info.voice.public_autoplay.description", defaultValue: "Off by default. Play incoming live voices aloud in public Nearby; trusted DMs and groups always auto-play unless muted.", comment: "Settings toggle description for public Nearby live voice auto-play")),
                        isOn: Binding(
                            get: { pttPreferences.publicAutoPlayEnabled && privacyMode == .everyday },
                            set: { pttPreferences.setPublicAutoPlayEnabled($0) }
                        )
                    )
                    .disabled(privacyMode == .stealth)
                    .accessibilityIdentifier("bitchat.settings.voice.public_autoplay")

                    Divider().opacity(0.35)

                    settingToggle(
                        title: Text(String(localized: "app_info.voice.cues.title", defaultValue: "Walkie-talkie cue tones", comment: "Settings toggle title for subtle walkie-talkie start/stop audio cues")),
                        subtitle: Text(String(localized: "app_info.voice.cues.description", defaultValue: "Play a brief tone and haptic tap when your live mic opens and closes.", comment: "Settings toggle description for walkie-talkie cue tones")),
                        isOn: Binding(
                            get: { pttPreferences.toneCuesEnabled },
                            set: { pttPreferences.setToneCuesEnabled($0) }
                        )
                    )
                    .accessibilityIdentifier("bitchat.settings.voice.cues")
                }
            }

            // 6. Advanced & Network (progressively disclosed so everyday Settings stays clean)
            VStack(alignment: .leading, spacing: 10) {
                settingsCard {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showAdvancedNetwork.toggle()
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.bitchatSystem(size: 15, weight: .semibold))
                                .foregroundColor(palette.secondary)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(String(localized: "app_info.settings.advanced.title", defaultValue: "Advanced & Network", comment: "Collapsible section title for relays, mesh bridge, custom push gateway, and location controls"))
                                    .bitchatFont(size: 13, weight: .semibold)
                                    .foregroundColor(textColor)
                                Text(String(localized: "app_info.settings.advanced.subtitle", defaultValue: "Mesh Bridge, Nostr relays, location, and topology.", comment: "Collapsible section subtitle for advanced network controls"))
                                    .bitchatFont(size: 11)
                                    .foregroundColor(secondaryTextColor)
                            }
                            Spacer()
                            Image(systemName: showAdvancedNetwork ? "chevron.up" : "chevron.down")
                                .font(.bitchatSystem(size: 11, weight: .semibold))
                                .foregroundColor(secondaryTextColor)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(
                        showAdvancedNetwork
                            ? String(localized: "common.expanded", defaultValue: "Expanded", comment: "Accessibility state for an expanded disclosure section")
                            : String(localized: "common.collapsed", defaultValue: "Collapsed", comment: "Accessibility state for a collapsed disclosure section")
                    )
                    .accessibilityIdentifier("bitchat.settings.advanced_toggle")
                }

                if showAdvancedNetwork {
                    settingsCard {
                        settingToggle(
                            title: Text(Strings.Settings.bridgeTitle),
                            subtitle: Text(Strings.Settings.bridgeSubtitle),
                            isOn: bridgeToggleBinding
                        )
                        .disabled(privacyMode == .stealth)
                        .accessibilityIdentifier("bitchat.settings.bridge")
                        if privacyMode == .stealth {
                            Text(verbatim: Strings.Settings.stealthAutomaticallyOffNote)
                                .bitchatFont(size: 11)
                                .foregroundColor(secondaryTextColor)
                        } else if bridgeService.isEnabled {
                            Text(bridgeCaption)
                                .bitchatFont(size: 11)
                                .foregroundColor(secondaryTextColor)
                        }
                    }

                    settingsCard {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: Strings.Settings.meshTTLTitle)
                                    .bitchatFont(size: 12, weight: .semibold)
                                    .foregroundColor(textColor)
                                Text(verbatim: Strings.Settings.meshTTLSubtitle)
                                    .bitchatFont(size: 11)
                                    .foregroundColor(secondaryTextColor)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 8)
                            Menu {
                                ForEach(Array(TransportConfig.messageTTLRange), id: \.self) { ttl in
                                    Button {
                                        meshMessageTTL = ttl
                                        MeshPacketTTLSettings.setTTL(ttl)
                                    } label: {
                                        menuItemLabel("\(ttl)", isSelected: meshMessageTTL == ttl)
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Text(verbatim: "\(privacyMode == .stealth ? TransportConfig.messageTTLDefault : meshMessageTTL)")
                                        .bitchatFont(size: 12, weight: .semibold)
                                        .foregroundColor(privacyMode == .stealth ? secondaryTextColor : palette.accent)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.bitchatSystem(size: 10))
                                        .foregroundColor(secondaryTextColor)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(palette.accent.opacity(privacyMode == .stealth ? 0.06 : 0.14))
                                )
                                .contentShape(Rectangle())
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .buttonStyle(.plain)
                            .disabled(privacyMode == .stealth)
                            .accessibilityIdentifier("bitchat.settings.mesh_ttl")
                        }
                        if privacyMode == .stealth {
                            Text(String(localized: "crew.radar.stealth_disabled", defaultValue: "Disabled in Stealth Mode", comment: "Caption shown under settings disabled in Stealth Mode"))
                                .bitchatFont(size: 11)
                                .foregroundColor(secondaryTextColor)
                        }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: MeshPacketTTLSettings.didChangeNotification)) { _ in
                        meshMessageTTL = MeshPacketTTLSettings.storedTTL
                    }

                    relaySettingsCard

                    #if DEBUG && os(iOS)
                    if privacyMode == .everyday {
                        settingsCard {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(String(localized: "push.wakeup.custom_gateway_title", defaultValue: "Custom Push Gateway", comment: "Advanced setting title for self-hosted push gateway URL"))
                                    .bitchatFont(size: 12, weight: .semibold)
                                    .foregroundColor(textColor)
                                Text(String(localized: "push.wakeup.custom_gateway_subtitle", defaultValue: "Optional: point background notifications at your own self-hosted gateway.", comment: "Advanced setting subtitle for custom push gateway URL"))
                                    .bitchatFont(size: 11)
                                    .foregroundColor(secondaryTextColor)
                                    .fixedSize(horizontal: false, vertical: true)

                                HStack(spacing: 8) {
                                    TextField(
                                        String(localized: "push.wakeup.gateway_placeholder", defaultValue: "https://bitchat-push.fly.dev", comment: "Placeholder for the optional push wakeup gateway URL"),
                                        text: $pushGatewayInput
                                    )
                                    .textFieldStyle(.roundedBorder)
                                    .autocorrectionDisabled()
                                    #if os(iOS)
                                    .textInputAutocapitalization(.never)
                                    .keyboardType(.URL)
                                    #endif
                                    Button {
                                        pushWakeupEnabled = true
                                        Task {
                                            await pushWakeupService.configure(enabled: true, gatewayURL: pushGatewayInput)
                                        }
                                    } label: {
                                        Text(String(localized: "push.wakeup.save", defaultValue: "Save", comment: "Button to save the push wakeup gateway URL"))
                                            .bitchatFont(size: 12, weight: .semibold)
                                            .foregroundColor(palette.accent)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    #endif

                    settingsCard {
                        switch locationChannelsModel.permissionState {
                        case .authorized:
                            Button(action: SystemSettings.location.open) {
                                Text(String(localized: "location_channels.action.remove_access"))
                                    .bitchatFont(size: 12, weight: .medium)
                                    .foregroundColor(palette.alertRed)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .background(Color.red.opacity(0.08))
                                    .cornerRadius(8)
                            }
                            .buttonStyle(.plain)
                        case .notDetermined:
                            Button(action: { locationChannelsModel.enableLocationChannels() }) {
                                Text(String(localized: "location_channels.action.request_permissions"))
                                    .bitchatFont(size: 12, weight: .medium)
                                    .foregroundColor(palette.accent)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .background(palette.accent.opacity(0.12))
                                    .cornerRadius(8)
                            }
                            .buttonStyle(.plain)
                        case .denied, .restricted:
                            VStack(alignment: .leading, spacing: 6) {
                                Text(String(localized: "location_channels.permission_denied"))
                                    .bitchatFont(size: 11)
                                    .foregroundColor(secondaryTextColor)
                                Button(String(localized: "location_channels.action.open_settings"), action: SystemSettings.location.open)
                                    .buttonStyle(.plain)
                                    .bitchatFont(size: 12, weight: .semibold)
                                    .foregroundColor(palette.accent)
                            }
                        }
                    }

                    if topologyProvider != nil {
                        settingsCard {
                            Button {
                                showTopology = true
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "point.3.connected.trianglepath.dotted")
                                        .font(.bitchatSystem(size: 15, weight: .semibold))
                                        .foregroundColor(palette.accentBlue)
                                        .frame(width: 24)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Strings.Network.topology.title
                                            .bitchatFont(size: 13, weight: .semibold)
                                            .foregroundColor(textColor)
                                        Strings.Network.topology.description
                                            .bitchatFont(size: 11)
                                            .foregroundColor(secondaryTextColor)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.bitchatSystem(size: 11, weight: .semibold))
                                        .flipsForRightToLeftLayoutDirection(true)
                                        .foregroundColor(secondaryTextColor)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("bitchat.settings.topology")
                        }
                    }
                }
            }

            // Public chats: what the mesh and location channels show.
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(verbatim: Strings.Settings.publicChatsTitle)

                settingsCard {
                    settingToggle(
                        title: Text(verbatim: Strings.Settings.spamFilterTitle),
                        subtitle: Text(verbatim: Strings.Settings.spamFilterSubtitle),
                        isOn: Binding(
                            get: { spamFilterEnabled },
                            set: { newValue in
                                spamFilterEnabled = newValue
                                SpamFilterSettings.isEnabled = newValue
                            }
                        )
                    )
                    .accessibilityIdentifier("bitchat.settings.spam_filter")
                }
            }

            #if DEBUG
            // Debug logging controls (untethered level override + ring-buffer export)
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(verbatim: "DEBUG LOGS")

                settingsCard {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(verbatim: "Capture Level")
                                .bitchatFont(size: 12, weight: .semibold)
                                .foregroundColor(textColor)
                            Spacer()
                            Text(verbatim: "\(debugLogCount) buffered")
                                .bitchatFont(size: 11)
                                .foregroundColor(secondaryTextColor)
                        }

                        Picker(selection: $debugLogLevel) {
                            Text(verbatim: "Debug").tag(SecureLogger.LogLevel.debug)
                            Text(verbatim: "Info").tag(SecureLogger.LogLevel.info)
                            Text(verbatim: "Warn").tag(SecureLogger.LogLevel.warning)
                            Text(verbatim: "Error").tag(SecureLogger.LogLevel.error)
                        } label: {
                            Text(verbatim: "Capture Level")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .onChange(of: debugLogLevel) { _, newValue in
                            SecureLogger.setPersistedMinimumLevel(newValue)
                            SecureLogger.info("Debug log level set to \(newValue.rawValue)", category: .session)
                            debugLogCount = SecureLogger.bufferedEntryCount
                        }

                        Text(
                            verbatim: SecureLogger.hasEnvironmentLevelOverride
                                ? "Launch env BITCHAT_LOG_LEVEL is active; changes here apply immediately and persist for untethered launches."
                                : "Persists across untethered launches on this device. Compiled out of Release builds."
                        )
                        .bitchatFont(size: 11)
                        .foregroundColor(secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 12) {
                            Button {
                                debugLogCount = SecureLogger.bufferedEntryCount
                                showDebugLogsSheet = true
                            } label: {
                                Label {
                                    Text(verbatim: "View & Export Logs")
                                } icon: {
                                    Image(systemName: "doc.text.magnifyingglass")
                                }
                                .bitchatFont(size: 12, weight: .semibold)
                                .foregroundColor(palette.accent)
                            }
                            .buttonStyle(.plain)

                            Spacer()

                            Button {
                                SecureLogger.clearBuffer()
                                debugLogCount = SecureLogger.bufferedEntryCount
                            } label: {
                                Text(verbatim: "Clear")
                                    .bitchatFont(size: 12)
                                    .foregroundColor(palette.alertRed)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.top, 2)
                    }
                }
            }
            .onAppear {
                debugLogLevel = SecureLogger.minimumLevel
                debugLogCount = SecureLogger.bufferedEntryCount
            }
            .sheet(isPresented: $showDebugLogsSheet, onDismiss: {
                debugLogCount = SecureLogger.bufferedEntryCount
            }) {
                DebugLogSheetView()
            }
            #endif

            // Danger zone
            if onPanicWipe != nil {
                VStack(alignment: .leading, spacing: 12) {
                    SectionHeader(verbatim: Strings.Settings.dangerTitle)

                    Button(action: { showPanicConfirmation = true }) {
                        Text(Strings.Settings.panicButton)
                            .bitchatFont(size: 12)
                            .foregroundColor(palette.alertRed)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(Color.red.opacity(0.08))
                            .cornerRadius(6)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("bitchat.settings.panic_wipe")
                    .alert(
                        Strings.Settings.panicConfirmTitle,
                        isPresented: $showPanicConfirmation
                    ) {
                        Button(Strings.Settings.panicConfirmAction, role: .destructive) {
                            onPanicWipe?()
                        }
                        Button(String(localized: "common.cancel"), role: .cancel) {}
                    }

                    Text(Strings.Settings.panicNote)
                        .bitchatFont(size: 11)
                        .foregroundColor(secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding()
    }
}
