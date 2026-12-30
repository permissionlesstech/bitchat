//
// AppInfoNetworkControls.swift
// bitchat
//

import SwiftUI

extension AppInfoView {
    #if os(iOS)
    @ViewBuilder
    var pushWakeupStatusLabel: some View {
        switch pushWakeupService.state {
        case .registered(let host, _):
            Text(verbatim: Self.pushRegisteredStatus(host: host))
                .bitchatFont(size: 11)
                .foregroundColor(palette.accent)
        case .registering:
            Text(String(localized: "push.wakeup.status.registering", defaultValue: "Registering with push gateway…", comment: "Status shown while registering with the push gateway"))
                .bitchatFont(size: 11)
                .foregroundColor(secondaryTextColor)
        case .awaitingToken:
            Text(String(localized: "push.wakeup.status.awaiting_token", defaultValue: "Waiting for APNs device token…", comment: "Status shown while waiting for iOS APNs token"))
                .bitchatFont(size: 11)
                .foregroundColor(secondaryTextColor)
        case .failed(let message):
            Text(message)
                .bitchatFont(size: 11)
                .foregroundColor(palette.alertRed)
        case .disabled:
            EmptyView()
        }
    }
    #endif

    func selectLanguage(_ code: String?) {
        let previous = AppLanguageSettings.canonicalCode(languageOverride)
        let next = code.map(AppLanguageSettings.canonicalCode) ?? ""
        AppLanguageSettings.setOverride(next.isEmpty ? nil : next)
        languageOverride = next
        if next != previous {
            showLanguageRestartNote = true
        }
    }

    func menuItemLabel(_ title: String, isSelected: Bool) -> some View {
        HStack {
            Text(title)
            if isSelected {
                Image(systemName: "checkmark")
            }
        }
    }

    /// The line under the mesh bridge toggle. A live cell keeps the existing
    /// caption, and adds the bridged-people count only when someone is there.
    var bridgeCaption: String {
        let people = bridgeService.bridgedPeerCount
        switch BridgeSettingsCaption.resolve(
            hasCell: bridgeService.activeCell != nil,
            people: people
        ) {
        case .noCell:
            return Strings.Settings.bridgeNoCell
        case .cell:
            return Strings.Settings.bridgeCell(bridgeService.activeCell ?? "")
        case .cellAndPeople:
            return Strings.Settings.bridgeCell(bridgeService.activeCell ?? "", people: people)
        }
    }

    var bridgeToggleBinding: Binding<Bool> {
        Binding(
            get: { bridgeService.isEnabled },
            set: { bridgeService.setEnabled($0) }
        )
    }

    /// Relay list editor. The built-in relays are four well-known hostnames, so
    /// a filter blocking four names ends internet-delivered private messages;
    /// adding one here is the only fix that does not need a new build.
    @ViewBuilder
    var relaySettingsCard: some View {
        settingsCard {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: Strings.Settings.relaysTitle)
                    .bitchatFont(size: 12, weight: .semibold)
                    .foregroundColor(textColor)
                Text(verbatim: Strings.Settings.relaysSubtitle)
                    .bitchatFont(size: 11)
                    .foregroundColor(secondaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ForEach(NostrRelayManager.builtInRelayURLs.sorted(), id: \.self) { relay in
                HStack(spacing: 6) {
                    Text(verbatim: relay)
                        .bitchatFont(size: 11)
                        .foregroundColor(secondaryTextColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(verbatim: Strings.Settings.relayBuiltIn)
                        .bitchatFont(size: 10)
                        .foregroundColor(secondaryTextColor)
                }
            }

            ForEach(customRelays, id: \.self) { relay in
                HStack(spacing: 6) {
                    Text(verbatim: relay)
                        .bitchatFont(size: 11)
                        .foregroundColor(textColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button {
                        NostrRelaySettings.remove(relay)
                        reloadCustomRelays()
                    } label: {
                        Image(systemName: "minus.circle")
                            .foregroundColor(palette.alertRed)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Strings.Settings.relayRemove)
                }
            }

            if customRelays.count < NostrRelaySettings.maxCustomRelays {
                HStack(spacing: 6) {
                    TextField(Strings.Settings.relayPlaceholder, text: $relayInput)
                        .textFieldStyle(.plain)
                        .bitchatFont(size: 11)
                        .foregroundColor(textColor)
                        .autocorrectionDisabled(true)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                        .onSubmit(addRelay)
                    let relayAddDisabled = relayInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    Button(action: addRelay) {
                        Text(verbatim: Strings.Settings.relayAdd)
                            .bitchatFont(size: 11, weight: .semibold)
                            .foregroundColor(palette.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(relayAddDisabled)
                    .opacity(relayAddDisabled ? 0.4 : 1.0)
                }
            }

            if let relayError {
                Text(verbatim: relayError)
                    .bitchatFont(size: 11)
                    .foregroundColor(palette.alertRed)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Stays visible while on, so a relay added later is not published unnoticed.
            if !customRelays.isEmpty || publishesCustomRelays {
                Divider().opacity(0.35)

                settingToggle(
                    title: Text(verbatim: Strings.Settings.relaysPublishTitle),
                    subtitle: Text(verbatim: Strings.Settings.relaysPublishSubtitle),
                    isOn: Binding(
                        get: { publishesCustomRelays && privacyMode == .everyday },
                        set: { NostrRelaySettings.setPublishCustomRelaysInDMList($0) }
                    )
                )
                .disabled(privacyMode == .stealth)
                .accessibilityIdentifier("bitchat.settings.publish_custom_relays")
            }
        }
        // The store can change from outside this view — a panic wipe clears it —
        // so follow it rather than trusting the value read at creation.
        .onReceive(NotificationCenter.default.publisher(for: NostrRelaySettings.didChangeNotification)) { _ in
            reloadCustomRelays()
        }
    }

    private func addRelay() {
        let candidate = relayInput
        switch NostrRelaySettings.add(candidate, builtIn: NostrRelayManager.builtInRelayURLs) {
        case .success:
            relayInput = ""
            relayError = nil
            reloadCustomRelays()
        case .failure(let failure):
            relayError = Strings.Settings.relayError(failure)
        }
    }

    private func reloadCustomRelays() {
        customRelays = NostrRelaySettings.customRelays()
        publishesCustomRelays = NostrRelaySettings.shouldPublishCustomRelaysInDMList()
    }

    var torToggleBinding: Binding<Bool> {
        Binding(
            get: { locationChannelsModel.userTorEnabled || privacyMode == .stealth },
            set: { newValue in
                if newValue {
                    locationChannelsModel.setUserTorEnabled(true)
                } else if privacyMode != .stealth {
                    showDisableTorConfirmation = true
                }
            }
        )
    }
}
