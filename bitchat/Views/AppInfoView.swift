import SwiftUI
#if DEBUG
import BitLogger
#endif

/// The sheet behind the "bitchat/" logo: a segmented Settings/Info surface.
/// Settings gathers every user preference (appearance, voice, connectivity
/// toggles, panic wipe); Info keeps the about content (how-to, features,
/// privacy, symbols legend).
struct AppInfoView: View {
    @Environment(\.dismiss) var dismiss
    @Environment(\.appTheme) private var theme
    @Environment(\.topCornerClearance) private var cornerClearance
    @ThemedPalette private var palette
    @AppStorage(AppTheme.storageKey) private var appThemeRawValue = AppTheme.liquidGlass.rawValue
    @Environment(LocationChannelsModel.self) private var locationChannelsModel
    @Environment(PrivateConversationModel.self) private var privateConversationModel: PrivateConversationModel?
    @ObservedObject private var bridgeService = BridgeService.shared
    @ObservedObject private var pushWakeupService = PushWakeupService.shared
    @ObservedObject private var cashuWallet = CashuWalletStore.shared

    /// Supplies the mesh topology map data. Nil (previews, missing wiring)
    /// hides the topology row entirely.
    var topologyProvider: (@MainActor () -> MeshTopologyDisplayModel)?
    /// Wipes all local data. Nil (previews, missing wiring) hides the danger
    /// zone entirely.
    var onPanicWipe: (@MainActor () -> Void)?
    /// Clears persisted encrypted chat history when switching to Stealth Mode or disabling history.
    var onClearPersistedHistory: (@MainActor () -> Void)?
    /// Optional nickname binding so users can edit their display name directly
    /// in Settings from any tab.
    var nicknameBinding: Binding<String>? = nil
    var onCommitNickname: (@MainActor () -> Void)? = nil
    /// When true, renders as a native root section using `AppTopBar` and
    /// `ThemedRootBackground` instead of a modal sheet with a Close button.
    var isEmbeddedInTab: Bool = false
    var navItems: [SectionNavItem<AppRootTab>] = []
    var onSelectTab: ((AppRootTab) -> Void)? = nil
    var onTripleTapPanic: (() -> Void)? = nil
    /// Non-nil on iPhone Duo's unfolded inner display: splits Settings (leading)
    /// and Info / Topology (trailing) across the physical hinge.
    var splitLayout: ContentSplitLayout? = nil

    @State private var showTopology = false
    #if DEBUG
    @State private var showDebugLogsSheet = false
    @State private var debugLogLevel: SecureLogger.LogLevel = SecureLogger.minimumLevel
    @State private var debugLogCount: Int = SecureLogger.bufferedEntryCount
    #endif
    @State private var showCashuWalletSheet = false
    @State private var showIdentitySyncSheet = false
    @State private var pushWakeupEnabled = PushWakeupSettings.isEnabled()
    #if DEBUG
    @State private var pushGatewayInput = PushWakeupSettings.effectiveGatewayURL()
    #endif
    @State private var privacyMode = PrivacyModeSettings.mode
    @State private var persistPrivateHistory = PrivacyModeSettings.persistPrivateHistory
    @State private var sendReadReceipts = PrivacyModeSettings.sendReadReceipts
    #if os(iOS)
    @State private var hideAppSwitcherScreen = PrivacyModeSettings.hideAppSwitcherScreen
    #endif
    private let pttPreferences = PTTPreferences.shared
    @State private var locationNotesEnabled = LocationNotesSettings.enabled
    @State private var hideMessagePreviews = NotificationPrivacySettings.hideMessagePreviews
    @State private var spamFilterEnabled = SpamFilterSettings.isEnabled
    @State private var customRelays = NostrRelaySettings.customRelays()
    @State private var relayInput = ""
    @State private var relayError: String?
    /// Sticky across opens: first-ever open lands on Info (the gentler
    /// introduction), and afterwards the sheet reopens wherever it was left.
    @AppStorage(AppInfoView.selectedPaneStorageKey) private var selectedPane: Pane = .info
    @State private var showPanicConfirmation = false
    @State private var showDisableTorConfirmation = false
    @State private var showAdvancedNetwork = false
    @AppStorage(AppLanguageSettings.overrideKey) private var languageOverride = ""
    /// The override changed this session; localization resolves at process
    /// start, so surface the restart hint.
    @State private var showLanguageRestartNote = false

    enum Pane: String {
        case settings
        case info
    }

    private static let selectedPaneStorageKey = "appInfo.selectedPane"

    /// Overwrites the remembered pane so the next presentation opens there.
    /// `selectedPane` is sticky by design; a caller whose control promises a
    /// specific pane (e.g., the Chats nickname button opens settings) uses this so the
    /// sheet doesn't land first-time users on the Info default instead.
    static func setSelectedPane(_ pane: Pane) {
        UserDefaults.standard.set(pane.rawValue, forKey: selectedPaneStorageKey)
    }

    private var selectedTheme: AppTheme {
        AppTheme(rawValue: appThemeRawValue) ?? .liquidGlass
    }

    private var textColor: Color { palette.primary }

    private var secondaryTextColor: Color { palette.secondary }

    // MARK: - Constants
    private enum Strings {
        static let appName = String(localized: "app_info.app_name")
        static let tagline = String(localized: "app_info.tagline")
        static let appearanceTitle = String(localized: "app_info.appearance.title")

        /// New keys carry their English copy inline (defaultValue) until the
        /// i18n pass lands them in the catalog; moved keys keep their homes.
        enum Settings {
            static let tabPickerLabel = String(localized: "app_info.tab.picker_label", defaultValue: "View", comment: "Accessibility label for the segmented control switching between the settings and info panes of the app info sheet")
            static let tabSettings = String(localized: "app_info.tab.settings", defaultValue: "Settings", comment: "Segmented control label for the settings pane of the app info sheet")
            static let tabInfo = String(localized: "app_info.tab.info", defaultValue: "Info", comment: "Segmented control label for the info pane of the app info sheet")

            static let languagePickerLabel = String(localized: "app_info.settings.language.picker_label", defaultValue: "App Language", comment: "Label of the app language picker row in settings")
            static let languageSystem = String(localized: "app_info.settings.language.system", defaultValue: "System Default", comment: "Menu option that clears the in-app language override so the app follows the device language")
            static let languageRestartNote = String(localized: "app_info.settings.language.restart_note", defaultValue: "Restart bitchat to apply the new language.", comment: "Caption shown after the user picks a different app language; the change takes effect on next launch")

            static let bridgeTitle = String(localized: "app_info.settings.bridge.title", defaultValue: "Mesh Bridge", comment: "Title of the mesh bridge toggle in settings")
            static let bridgeSubtitle = String(localized: "app_info.settings.bridge.subtitle", defaultValue: "Joins nearby mesh islands over the internet: what you say in Nearby also reaches people in your area beyond radio range, marked with the network glyph. While you have internet, your device also carries bridge and place traffic for nearby phones without it.", comment: "Subtitle explaining what the mesh bridge toggle does")
            static func bridgeCell(_ cell: String) -> String {
                String(
                    format: String(localized: "app_info.settings.bridge.cell", defaultValue: "Rendezvous cell: %@", comment: "Caption under the mesh bridge toggle showing the geohash cell the bridge is meeting on"),
                    locale: .current,
                    cell
                )
            }
            /// The cell caption plus how many people are across the bridge.
            /// The count is a plural substitution, so "1 person" and "2 people"
            /// are separate translations.
            static func bridgeCell(_ cell: String, people: Int) -> String {
                String(
                    format: String(
                        localized: "app_info.settings.bridge.cell_people",
                        defaultValue: "Rendezvous cell: %1$@ · %2$#@people@",
                        comment: "Caption under the mesh bridge toggle: the rendezvous cell and a plural count of people across the bridge"
                    ),
                    locale: .current,
                    cell,
                    people
                )
            }
            static let bridgeNoCell = String(localized: "app_info.settings.bridge.no_cell", defaultValue: "No rendezvous cell yet — needs location access or a nearby bridge peer.", comment: "Caption under the mesh bridge toggle when the bridge is on but has no geohash cell to meet on")

            // Moved from LocationChannelsSheet; keys unchanged. (The former
            // internet-gateway toggle is gone: the bridge switch drives all
            // internet sharing, including geohash-channel gatewaying.)
            static let torTitle = String(localized: "location_channels.tor.title")
            // Replaces `location_channels.tor.subtitle`, which described the
            // setting as location-channels-only. It covers private messages and
            // relay-directory refreshes too, and said nothing about the cost of
            // switching it off.
            static let torSubtitle = String(localized: "app_info.settings.tor.subtitle", defaultValue: "Sends internet traffic through Tor so relay operators see Tor's address instead of yours. Covers Places and private messages delivered over the internet.", comment: "Subtitle for the tor routing toggle in settings, explaining what it covers")
            static let torOffWarning = String(localized: "app_info.settings.tor.off_warning", defaultValue: "Tor is off: relays you connect to can see your IP address, including relays carrying your private messages.", comment: "Warning shown under the tor toggle while tor is switched off, stating that relay operators can see the device IP address")
            static let torDisableConfirmTitle = String(localized: "app_info.settings.tor.disable_confirm_title", defaultValue: "Disable Tor Routing?", comment: "Confirmation dialog title when explicitly turning Tor off in settings")
            static let torDisableConfirmMessage = String(localized: "app_info.settings.tor.disable_confirm_message", defaultValue: "Without Tor, Nostr relays you connect to can see your IP address and approximate location, including relays carrying your private messages and Places.", comment: "Confirmation dialog message explaining the privacy cost of disabling Tor")
            static let torDisableConfirmAction = String(localized: "app_info.settings.tor.disable_confirm_action", defaultValue: "Disable Tor", comment: "Destructive button confirming the user wants to disable Tor routing")
            static let torDisableConfirmCancel = String(localized: "app_info.settings.tor.disable_confirm_cancel", defaultValue: "Keep Tor On", comment: "Cancel button keeping Tor routing enabled")
            static let stealthAlwaysOnNote = String(localized: "app_info.settings.stealth.always_on", defaultValue: "Always on in Stealth Mode.", comment: "Caption shown under settings forced ON while Stealth Mode is active")
            static let stealthAutomaticallyOffNote = String(localized: "app_info.settings.stealth.auto_off", defaultValue: "Automatically off in Stealth Mode.", comment: "Caption shown under settings forced OFF while Stealth Mode is active")

            static let relaysTitle = String(localized: "app_info.settings.relays.title", defaultValue: "Private Message Relays", comment: "Title of the relay list editor in settings")
            static let relaysSubtitle = String(localized: "app_info.settings.relays.subtitle", defaultValue: "When the mesh can't reach someone, private messages travel through these relays. Built-in relays are well-known addresses that a network filter can block, so you can add your own.", comment: "Subtitle explaining what the relay list is for and why someone would add a relay")
            static let relayBuiltIn = String(localized: "app_info.settings.relays.built_in", defaultValue: "Built in", comment: "Label marking a relay as one of the built-in relays, which cannot be removed")
            static let relayPlaceholder = String(localized: "app_info.settings.relays.placeholder", defaultValue: "wss://relay.example.com", comment: "Placeholder text in the field for adding a relay address")
            static let relayAdd = String(localized: "app_info.settings.relays.add", defaultValue: "Add", comment: "Button that adds the typed relay address to the list")
            static let relayRemove = String(localized: "app_info.settings.relays.remove", defaultValue: "Remove relay", comment: "Accessibility label for the button that removes an added relay")

            static func relayError(_ failure: NostrRelaySettings.AddFailure) -> String {
                switch failure {
                case .malformed:
                    return String(localized: "app_info.settings.relays.error.malformed", defaultValue: "That doesn't look like a relay address. Try wss://host.", comment: "Error shown when a typed relay address cannot be parsed")
                case .alreadyPresent:
                    return String(localized: "app_info.settings.relays.error.duplicate", defaultValue: "That relay is already in the list.", comment: "Error shown when the typed relay address is already in the list")
                case .limitReached:
                    return String(
                        format: String(localized: "app_info.settings.relays.error.limit", defaultValue: "You can add up to %d relays.", comment: "Error shown when the relay list is already at its maximum size; %d is that maximum"),
                        locale: .current,
                        NostrRelaySettings.maxCustomRelays
                    )
                }
            }
            static let toggleOn = String(localized: "common.toggle.on")
            static let toggleOff = String(localized: "common.toggle.off")

            static let publicChatsTitle = String(localized: "app_info.settings.public_chats.title", defaultValue: "PUBLIC CHATS", comment: "Section header (uppercase) for settings about public chats, such as the spam filter")
            static let spamFilterTitle = String(localized: "app_info.settings.spam_filter.title", defaultValue: "Spam Filter", comment: "Title of the setting that hides spam in public mesh and location channels")
            static let spamFilterSubtitle = String(localized: "app_info.settings.spam_filter.subtitle", defaultValue: "Hides public messages from people who post too fast, repeat themselves, or flood links. Private messages are never filtered. On by default.", comment: "Subtitle explaining what the spam filter hides and that private messages are never filtered")

            static let hidePreviewsTitle = String(localized: "app_info.settings.hide_previews.title", defaultValue: "Hide Message Previews", comment: "Title of the setting that keeps message text, sender names, and geohashes out of lock-screen notifications")
            static let hidePreviewsSubtitle = String(localized: "app_info.settings.hide_previews.subtitle", defaultValue: "Notifications say something arrived without showing the message, sender, or place. Anyone holding your locked phone learns nothing from the lock screen. On by default.", comment: "Subtitle explaining what hiding notification message previews does")
            #if os(iOS)
            static let hideAppSwitcherTitle = String(localized: "app_info.settings.hide_app_switcher.title", defaultValue: "Hide Screen in App Switcher", comment: "Title of the iOS setting that covers the screen with a placeholder when backgrounded")
            static let hideAppSwitcherSubtitle = String(localized: "app_info.settings.hide_app_switcher.subtitle", defaultValue: "Covers the screen when you leave bitchat so iOS doesn't save a snapshot of your open chat. Off by default in Everyday Mode for faster app switching; always on in Stealth Mode or when chat history is off.", comment: "Subtitle explaining what hiding the screen in the iOS app switcher does")
            static let ramOnlyAlwaysOnNote = String(localized: "app_info.settings.ram_only.always_on", defaultValue: "Always on while chat history is off.", comment: "Caption shown under app-switcher privacy when forced on because local chat history is disabled")
            #endif

            static let dangerTitle = String(localized: "app_info.settings.danger.title", defaultValue: "DANGER ZONE", comment: "Section header (uppercase) for destructive actions in settings")
            static let panicButton = String(localized: "app_info.settings.danger.panic_button", defaultValue: "Panic Wipe", comment: "Button in the settings danger zone that erases all local data after confirmation")
            static let panicNote = String(localized: "app_info.settings.danger.panic_note", defaultValue: "Erases all messages, keys, and identity from this device.", comment: "Caption under the panic wipe button explaining what it does")
            static let panicConfirmTitle = String(localized: "app_info.settings.danger.panic_confirm_title", defaultValue: "Wipe All Data?", comment: "Title of the confirmation dialog before a panic wipe")
            static let panicConfirmAction = String(localized: "app_info.settings.danger.panic_confirm_action", defaultValue: "Wipe Everything", comment: "Destructive confirmation button that performs the panic wipe")
        }

        enum Features {
            static let encryption = AppInfoFeatureInfo(
                icon: "lock.shield",
                title: "app_info.features.encryption.title",
                description: "app_info.features.encryption.description"
            )
        }

        enum Legend {
            static let title = String(localized: "app_info.legend.title")
            /// Every glyph the peer lists and headers use, in one place —
            /// nothing else in the app defines them. A nil color renders in
            /// the theme's primary text color.
            static let items: [(icon: String, color: Color?, text: String)] = [
                ("antenna.radiowaves.left.and.right", nil, String(localized: "app_info.legend.mesh_connected")),
                ("point.3.filled.connected.trianglepath.dotted", nil, String(localized: "app_info.legend.mesh_relayed")),
                ("globe", nil, String(localized: "app_info.legend.nostr")),
                ("network", Color.cyan, String(localized: "app_info.legend.bridged", defaultValue: "message arrived across a mesh bridge", comment: "Symbols legend entry for the cyan network glyph shown on messages carried across a mesh bridge")),
                ("person", nil, String(localized: "app_info.legend.offline")),
                ("mappin.and.ellipse", nil, String(localized: "app_info.legend.location_nearby")),
                ("face.dashed", nil, String(localized: "app_info.legend.teleported")),
                ("lock.fill", nil, String(localized: "app_info.legend.encrypted")),
                ("lock.slash", nil, String(localized: "app_info.legend.encryption_failed")),
                ("checkmark.seal.fill", nil, String(localized: "app_info.legend.verified")),
                ("envelope.fill", nil, String(localized: "app_info.legend.unread")),
                ("nosign", nil, String(localized: "app_info.legend.blocked"))
            ]
        }

        enum Voice {
            static let title = String(localized: "app_info.voice.title")
            // The live-voice title/description keys are referenced inline at
            // the toggle (they ride the shared settingToggle now).
        }

        enum Location {
            static let notes = AppInfoFeatureInfo(
                icon: "mappin.and.ellipse",
                title: "app_info.location.notes.title",
                description: "app_info.location.notes.description"
            )
        }

        enum Network {
            static let topology = AppInfoFeatureInfo(
                icon: "point.3.connected.trianglepath.dotted",
                title: "app_info.network.topology.title",
                description: "app_info.network.topology.description"
            )
        }

        enum Privacy {
            static let title = String(localized: "app_info.privacy.title")
            static let noTracking = AppInfoFeatureInfo(
                icon: "eye.slash",
                title: "app_info.privacy.no_tracking.title",
                description: "app_info.privacy.no_tracking.description"
            )
            static let panic = AppInfoFeatureInfo(
                icon: "hand.raised.fill",
                title: "app_info.privacy.panic.title",
                description: "app_info.privacy.panic.description"
            )
        }

    }

    @ViewBuilder
    private var tabBody: some View {
        if let layout = splitLayout {
            splitTabBody(layout: layout)
        } else {
            singleColumnTabBody
        }
    }

    private func splitTabBody(layout: ContentSplitLayout) -> some View {
        let leadingBar = AppTopBar {
            if !navItems.isEmpty, let onSelectTab {
                SectionNavMenu(
                    currentTab: .settings,
                    items: navItems,
                    onSelect: onSelectTab
                )
            } else {
                Text(String(localized: "chats.accessibility.settings", defaultValue: "Settings", comment: "Title for Settings tab"))
                    .bitchatFont(size: 19, weight: .bold)
                    .foregroundColor(palette.primary)
                    .lineLimit(1)
            }
        } trailing: {
            EmptyView()
        }
        .stealthTripleTapPanicWipe {
            onTripleTapPanic?()
        }

        let trailingBar = AppTopBar {
            Text(Strings.Settings.tabInfo.capitalized)
                .bitchatFont(size: 19, weight: .bold)
                .foregroundColor(palette.primary)
                .lineLimit(1)
        } trailing: {
            EmptyView()
        }

        return HStack(spacing: 0) {
            splitPane(topBar: leadingBar) {
                settingsContent
            }
            .frame(width: layout.leadingWidth)
            .environment(\.topCornerClearance, cornerClearance.forLeadingPane)

            ContentColumnGap(width: layout.gapWidth)

            splitPane(topBar: trailingBar) {
                infoContent
            }
            .frame(width: layout.trailingWidth)
            .environment(\.topCornerClearance, cornerClearance.forTrailingPane)
        }
        .onReceive(NotificationCenter.default.publisher(for: PrivacyModeSettings.didChangeNotification)) { _ in
            privacyMode = PrivacyModeSettings.mode
            persistPrivateHistory = PrivacyModeSettings.persistPrivateHistory
            sendReadReceipts = PrivacyModeSettings.sendReadReceipts
            hideMessagePreviews = NotificationPrivacySettings.hideMessagePreviews
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemedRootBackground())
        .onDisappear {
            onCommitNickname?()
        }
    }

    @ViewBuilder
    private func splitPane<Bar: View, Content: View>(
        topBar: Bar,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let scroll = ScrollView { content() }
        if theme.usesGlassChrome {
            scroll
                .contentMargins(.top, ChromeMetrics.barHeight + 10, for: .scrollContent)
                .contentMargins(.top, ChromeMetrics.barHeight + 10, for: .scrollIndicators)
                .overlay(alignment: .top) { topBar }
        } else {
            VStack(spacing: 0) {
                topBar
                scroll
            }
        }
    }

    private var singleColumnTabBody: some View {
        let topBar = AppTopBar {
            if !navItems.isEmpty, let onSelectTab {
                SectionNavMenu(
                    currentTab: .settings,
                    items: navItems,
                    onSelect: onSelectTab
                )
            } else {
                Text(
                    selectedPane == .settings
                        ? String(localized: "chats.accessibility.settings", defaultValue: "Settings", comment: "Title for Settings tab")
                        : Strings.Settings.tabInfo.capitalized
                )
                .bitchatFont(size: 19, weight: .bold)
                .foregroundColor(palette.primary)
                .lineLimit(1)
            }
        } trailing: {
            Picker(Strings.Settings.tabPickerLabel, selection: $selectedPane) {
                Text(Strings.Settings.tabSettings.capitalized).tag(Pane.settings)
                Text(Strings.Settings.tabInfo.capitalized).tag(Pane.info)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 156)
        }
        .stealthTripleTapPanicWipe {
            onTripleTapPanic?()
        }

        let scrollBody = ScrollView {
            paneContent
        }

        return Group {
            if theme.usesGlassChrome {
                scrollBody
                    .contentMargins(.top, ChromeMetrics.barHeight + 10, for: .scrollContent)
                    .contentMargins(.top, ChromeMetrics.barHeight + 10, for: .scrollIndicators)
                    .overlay(alignment: .top) { topBar }
            } else {
                VStack(spacing: 0) {
                    topBar
                    scrollBody
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: PrivacyModeSettings.didChangeNotification)) { _ in
            privacyMode = PrivacyModeSettings.mode
            persistPrivateHistory = PrivacyModeSettings.persistPrivateHistory
            sendReadReceipts = PrivacyModeSettings.sendReadReceipts
            #if os(iOS)
            hideAppSwitcherScreen = PrivacyModeSettings.hideAppSwitcherScreen
            #endif
            hideMessagePreviews = NotificationPrivacySettings.hideMessagePreviews
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemedRootBackground())
        .onDisappear {
            onCommitNickname?()
        }
    }

    private var sheetBody: some View {
        VStack(spacing: 0) {
            ThemedSheetHeader(
                title: selectedPane == .settings
                    ? String(localized: "chats.accessibility.settings", defaultValue: "Settings", comment: "Title for Settings sheet")
                    : String(localized: "app_info.tab.info", defaultValue: "Info", comment: "Title for Info sheet"),
                onClose: {
                    onCommitNickname?()
                    dismiss()
                }
            )

            panePicker

            ScrollView {
                paneContent
            }
        }
        .themedSheetBackground()
    }

    var body: some View {
        Group {
            if isEmbeddedInTab {
                tabBody
            } else {
                sheetBody
                    #if os(macOS)
                    .frame(minWidth: 520, idealWidth: 580, minHeight: 620, idealHeight: 680)
                    #endif
            }
        }
        .foregroundColor(textColor)
        .sheet(isPresented: $showTopology) {
            if let topologyProvider {
                MeshTopologyView(provider: topologyProvider)
            }
        }
    }

    // MARK: - Pane switching

    private var panePicker: some View {
        Picker(Strings.Settings.tabPickerLabel, selection: $selectedPane) {
            Text(Strings.Settings.tabSettings.capitalized).tag(Pane.settings)
            Text(Strings.Settings.tabInfo.capitalized).tag(Pane.info)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private var paneContent: some View {
        switch selectedPane {
        case .settings:
            settingsContent
        case .info:
            infoContent
        }
    }

    // MARK: - Settings pane

    @ViewBuilder
    private var settingsContent: some View {
        VStack(alignment: .leading, spacing: 20) {
            // 1. Profile
            if let nicknameBinding {
                VStack(alignment: .leading, spacing: 8) {
                    SectionHeader(verbatim: String(localized: "app_info.settings.profile.title", defaultValue: "PROFILE", comment: "Section header for display nickname in settings"))

                    settingsCard {
                        HStack(spacing: 8) {
                            Image(systemName: "person.circle.fill")
                                .font(.system(size: 20))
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
                                privacyMode = newMode
                                PrivacyModeSettings.applyMode(
                                    newMode,
                                    onClearPersistedHistory: onClearPersistedHistory
                                )
                                persistPrivateHistory = PrivacyModeSettings.persistPrivateHistory
                                PushNotificationExtensionBridge.syncPersistPrivateHistory(persistPrivateHistory)
                                sendReadReceipts = PrivacyModeSettings.sendReadReceipts
                                #if os(iOS)
                                hideAppSwitcherScreen = PrivacyModeSettings.hideAppSwitcherScreen
                                #endif
                                hideMessagePreviews = NotificationPrivacySettings.hideMessagePreviews
                            }
                        )
                    ) {
                        Text(String(localized: "app_info.settings.privacy_mode.everyday", defaultValue: "Everyday", comment: "Everyday mode option")).tag(PrivacyMode.everyday)
                        Text(String(localized: "app_info.settings.privacy_mode.stealth", defaultValue: "Stealth", comment: "Stealth mode option")).tag(PrivacyMode.stealth)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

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
                                persistPrivateHistory = newValue
                                PrivacyModeSettings.setPersistPrivateHistory(newValue)
                                #if os(iOS)
                                hideAppSwitcherScreen = PrivacyModeSettings.hideAppSwitcherScreen
                                #endif
                                PushNotificationExtensionBridge.syncPersistPrivateHistory(newValue)
                                if !newValue {
                                    onClearPersistedHistory?()
                                }
                            }
                        )
                    )
                    .disabled(privacyMode == .stealth)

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

                    Divider().opacity(0.35)

                    settingToggle(
                        title: Text(verbatim: Strings.Settings.hidePreviewsTitle),
                        subtitle: Text(verbatim: Strings.Settings.hidePreviewsSubtitle),
                        isOn: Binding(
                            get: { hideMessagePreviews || privacyMode == .stealth },
                            set: { newValue in
                                hideMessagePreviews = newValue
                                NotificationPrivacySettings.hideMessagePreviews = newValue
                                PushNotificationExtensionBridge.syncHideMessagePreviews(newValue)
                            }
                        )
                    )
                    .disabled(privacyMode == .stealth)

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
                    .confirmationDialog(
                        Strings.Settings.torDisableConfirmTitle,
                        isPresented: $showDisableTorConfirmation,
                        titleVisibility: .visible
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

                    if privacyMode == .stealth {
                        Text(verbatim: Strings.Settings.stealthAutomaticallyOffNote)
                            .bitchatFont(size: 11)
                            .foregroundColor(secondaryTextColor)
                    } else if pushWakeupEnabled {
                        pushWakeupStatusLabel
                    }
                }
            }

            // 4. Sync, Wallet & Appearance
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(verbatim: String(localized: "app_info.settings.essentials.title", defaultValue: "SYNC, WALLET & STYLE", comment: "Section header for device sync, pocket wallet, appearance, and language"))

                settingsCard {
                    Button {
                        showIdentitySyncSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "laptopcomputer.and.iphone")
                                .font(.system(size: 16, weight: .semibold))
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
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(secondaryTextColor)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Divider().opacity(0.35)

                    Button {
                        showCashuWalletSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "bolt.circle.fill")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundColor(.orange)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(String(localized: "cashu.wallet.title", defaultValue: "Pocket Wallet", comment: "Title of the built-in offline Cashu ecash wallet sheet"))
                                    .bitchatFont(size: 13, weight: .semibold)
                                    .foregroundColor(textColor)
                                Text(verbatim: "\(cashuWallet.spendableBalance(unit: "sat")) sat")
                                    .bitchatFont(size: 11)
                                    .foregroundColor(secondaryTextColor)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(secondaryTextColor)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Divider().opacity(0.35)

                    HStack(spacing: 10) {
                        Image(systemName: "paintbrush.fill")
                            .font(.system(size: 15, weight: .semibold))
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
                                menuItemLabel(AppLanguageSettings.endonym(for: code), isSelected: languageOverride == code)
                            }
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "globe")
                                .font(.system(size: 15, weight: .semibold))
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
                                .font(.system(size: 10))
                                .foregroundColor(secondaryTextColor)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if showLanguageRestartNote {
                        Text(Strings.Settings.languageRestartNote)
                            .bitchatFont(size: 11)
                            .foregroundColor(secondaryTextColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .sheet(isPresented: $showCashuWalletSheet) {
                CashuWalletSheetView()
            }
            .sheet(isPresented: $showIdentitySyncSheet) {
                IdentitySyncSheetView(
                    currentNickname: nicknameBinding?.wrappedValue ?? "",
                    groupStore: privateConversationModel?.groupStore ?? GroupStore(keychain: KeychainManager.makeDefault(), persistsToDisk: false),
                    onNicknameRestored: { newNick in
                        nicknameBinding?.wrappedValue = newNick
                        onCommitNickname?()
                    },
                    onIdentityReloaded: { previousNostrIdentity in
                        privateConversationModel?.reloadIdentityAfterRestore(previousNostrIdentity: previousNostrIdentity)
                    }
                )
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

                    Divider().opacity(0.35)

                    settingToggle(
                        title: Text(String(localized: "app_info.voice.cues.title", defaultValue: "Walkie-talkie cue tones", comment: "Settings toggle title for subtle walkie-talkie start/stop audio cues")),
                        subtitle: Text(String(localized: "app_info.voice.cues.description", defaultValue: "Play a brief tone and haptic tap when your live mic opens and closes.", comment: "Settings toggle description for walkie-talkie cue tones")),
                        isOn: Binding(
                            get: { pttPreferences.toneCuesEnabled },
                            set: { pttPreferences.setToneCuesEnabled($0) }
                        )
                    )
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
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(palette.secondary)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(String(localized: "app_info.settings.advanced.title", defaultValue: "Advanced & Network", comment: "Collapsible section title for relays, mesh bridge, custom push gateway, and location controls"))
                                    .bitchatFont(size: 13, weight: .semibold)
                                    .foregroundColor(textColor)
                                Text(String(localized: "app_info.settings.advanced.subtitle", defaultValue: "Mesh Bridge, Nostr relays, custom push server, location, and topology.", comment: "Collapsible section subtitle for advanced network controls"))
                                    .bitchatFont(size: 11)
                                    .foregroundColor(secondaryTextColor)
                            }
                            Spacer()
                            Image(systemName: showAdvancedNetwork ? "chevron.up" : "chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(secondaryTextColor)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                if showAdvancedNetwork {
                    settingsCard {
                        settingToggle(
                            title: Text(Strings.Settings.bridgeTitle),
                            subtitle: Text(Strings.Settings.bridgeSubtitle),
                            isOn: bridgeToggleBinding
                        )
                        .disabled(privacyMode == .stealth)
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

                    relaySettingsCard

                    #if DEBUG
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
                        settingToggle(
                            title: Strings.Location.notes.title,
                            subtitle: Strings.Location.notes.description,
                            isOn: Binding(
                                get: { locationNotesEnabled },
                                set: { newValue in
                                    locationNotesEnabled = newValue
                                    LocationNotesSettings.enabled = newValue
                                    if newValue {
                                        locationChannelsModel.enableLocationChannels()
                                    }
                                }
                            )
                        )

                        Divider().opacity(0.35)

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
                                        .font(.system(size: 15, weight: .semibold))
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
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(secondaryTextColor)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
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
                    .confirmationDialog(
                        Strings.Settings.panicConfirmTitle,
                        isPresented: $showPanicConfirmation,
                        titleVisibility: .visible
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

    @ViewBuilder
    private var pushWakeupStatusLabel: some View {
        switch pushWakeupService.state {
        case .registered(let host, _):
            Text(String(localized: "push.wakeup.status.registered", defaultValue: "Registered on \(host)", comment: "Status shown when background push wake-ups are registered with a gateway"))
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

    private func selectLanguage(_ code: String?) {
        let previous = languageOverride
        AppLanguageSettings.setOverride(code)
        languageOverride = code ?? ""
        if languageOverride != previous {
            showLanguageRestartNote = true
        }
    }

    private func menuItemLabel(_ title: String, isSelected: Bool) -> some View {
        HStack {
            Text(title)
            if isSelected {
                Image(systemName: "checkmark")
            }
        }
    }

    /// The line under the mesh bridge toggle. A live cell keeps the existing
    /// caption, and adds the bridged-people count only when someone is there.
    private var bridgeCaption: String {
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

    private var bridgeToggleBinding: Binding<Bool> {
        Binding(
            get: { bridgeService.isEnabled },
            set: { bridgeService.setEnabled($0) }
        )
    }

    /// Relay list editor. The built-in relays are four well-known hostnames, so
    /// a filter blocking four names ends internet-delivered private messages;
    /// adding one here is the only fix that does not need a new build.
    @ViewBuilder
    private var relaySettingsCard: some View {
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
                    Button(action: addRelay) {
                        Text(verbatim: Strings.Settings.relayAdd)
                            .bitchatFont(size: 11, weight: .semibold)
                            .foregroundColor(palette.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(relayInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            if let relayError {
                Text(verbatim: relayError)
                    .bitchatFont(size: 11)
                    .foregroundColor(palette.alertRed)
                    .fixedSize(horizontal: false, vertical: true)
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
    }

    private var torToggleBinding: Binding<Bool> {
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

    /// Unified card container matching Places, Groups, and Add Friend sheets.
    private func settingsCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ThemedCard(padding: 14, spacing: 8, content: content)
    }

    /// A title+subtitle row driving an IRC-style on/off pill — the one
    /// toggle style every setting uses.
    private func settingToggle(title: Text, subtitle: Text, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                title
                    .bitchatFont(size: 12, weight: .semibold)
                    .foregroundColor(textColor)
                subtitle
                    .bitchatFont(size: 11)
                    .foregroundColor(secondaryTextColor)
            }
        }
        .toggleStyle(IRCToggleStyle(accent: palette.accent, onLabel: Strings.Settings.toggleOn, offLabel: Strings.Settings.toggleOff))
    }

    // MARK: - Info pane

    @ViewBuilder
    private var infoContent: some View {
        VStack(alignment: .leading, spacing: 20) {
            // Branded Header
            VStack(alignment: .center, spacing: 6) {
                Text(Strings.appName)
                    .bitchatFont(size: 30, weight: .bold)
                    .foregroundColor(textColor)

                Text(Strings.tagline)
                    .bitchatFont(size: 14)
                    .foregroundColor(secondaryTextColor)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)

            // Quick Guide (matches the 4 root tabs in plain language)
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(verbatim: String(localized: "app_info.quick_guide.title", defaultValue: "QUICK GUIDE", comment: "Section header for friendly quick guide in Info tab"))

                settingsCard {
                    infoGuideRow(
                        icon: "bubble.left.and.bubble.right.fill",
                        tint: palette.accent,
                        title: String(localized: "onboarding.feature.chats.title", defaultValue: "Chats", comment: "Quick guide title for Chats"),
                        detail: String(localized: "app_info.quick_guide.chats", defaultValue: "Private 1:1 messages and encrypted groups that work seamlessly over the internet and automatically switch to Bluetooth mesh offline.", comment: "Quick guide description for Chats")
                    )

                    Divider().opacity(0.35)

                    infoGuideRow(
                        icon: "antenna.radiowaves.left.and.right",
                        tint: palette.accentBlue,
                        title: String(localized: "onboarding.feature.nearby.title", defaultValue: "Nearby", comment: "Quick guide title for Nearby"),
                        detail: String(localized: "app_info.quick_guide.nearby", defaultValue: "Public local room powered by multi-hop Bluetooth mesh — plus live walkie-talkie voice with people around you.", comment: "Quick guide description for Nearby")
                    )

                    Divider().opacity(0.35)

                    infoGuideRow(
                        icon: "globe.americas.fill",
                        tint: .purple,
                        title: String(localized: "onboarding.feature.places.title", defaultValue: "Places", comment: "Quick guide title for Places"),
                        detail: String(localized: "app_info.quick_guide.places", defaultValue: "Explore city channels, local feeds, and Location Notes around the world on the 3D globe.", comment: "Quick guide description for Places")
                    )
                }
            }

            // Privacy & Security
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(Strings.Privacy.title)

                settingsCard {
                    FeatureRow(info: Strings.Features.encryption)
                    Divider().opacity(0.35)
                    FeatureRow(info: Strings.Privacy.noTracking)
                    Divider().opacity(0.35)
                    FeatureRow(info: Strings.Privacy.panic)
                }
            }

            // Compact Symbols Guide (scannable 2-column grid)
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(Strings.Legend.title)

                settingsCard {
                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), alignment: .leading),
                            GridItem(.flexible(), alignment: .leading)
                        ],
                        alignment: .leading,
                        spacing: 12
                    ) {
                        ForEach(Strings.Legend.items, id: \.icon) { item in
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: item.icon)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(item.color ?? palette.accent)
                                    .frame(width: 20, alignment: .center)

                                Text(item.text)
                                    .bitchatFont(size: 11)
                                    .foregroundColor(secondaryTextColor)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
            }
        }
        .padding()
    }

    private func infoGuideRow(
        icon: String,
        tint: Color,
        title: String,
        detail: String
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(tint)
                .frame(width: 30, height: 30)
                .background(tint.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .bitchatFont(size: 14, weight: .semibold)
                    .foregroundColor(textColor)
                Text(detail)
                    .bitchatFont(size: 12)
                    .foregroundColor(secondaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct AppInfoFeatureInfo {
    let icon: String
    let title: Text
    let description: Text

    /// Catalog-backed strings (existing keys).
    init(icon: String, title: StaticString, description: StaticString) {
        self.icon = icon
        self.title = Text(String(localized: title))
        self.description = Text(String(localized: description))
    }
}

struct SectionHeader: View {
    private let title: Text
    @ThemedPalette private var palette

    private var textColor: Color { palette.primary }

    init(_ title: String) {
        self.title = Text(title)
    }

    /// For pre-resolved strings (new keys with inline defaultValue).
    init(verbatim title: String) {
        self.title = Text(title)
    }

    var body: some View {
        title
            .bitchatFont(size: 16, weight: .bold)
            .foregroundColor(textColor)
            .padding(.top, 8)
    }
}

struct FeatureRow: View {
    let info: AppInfoFeatureInfo
    @ThemedPalette private var palette

    private var textColor: Color { palette.primary }

    private var secondaryTextColor: Color { palette.secondary }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: info.icon)
                .font(.bitchatSystem(size: 20))
                .foregroundColor(textColor)
                .frame(width: 30)

            VStack(alignment: .leading, spacing: 4) {
                info.title
                    .bitchatFont(size: 14, weight: .semibold)
                    .foregroundColor(textColor)

                info.description
                    .bitchatFont(size: 12)
                    .foregroundColor(secondaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()
        }
    }
}

#Preview("Default") {
    AppInfoView()
        .environment(LocationChannelsModel())
}

#Preview("Dynamic Type XXL") {
    AppInfoView()
        .environment(LocationChannelsModel())
        .environment(\.sizeCategory, .accessibilityExtraExtraExtraLarge)
}

#Preview("Dynamic Type XS") {
    AppInfoView()
        .environment(LocationChannelsModel())
        .environment(\.sizeCategory, .extraSmall)
}
