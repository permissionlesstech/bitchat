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
    @Environment(\.usesVerticalChromeRail) private var usesVerticalChromeRail
    @Environment(\.topCornerClearance) private var cornerClearance
    @ScaledMetric(relativeTo: .body) private var topBarHeight: CGFloat = ChromeMetrics.barHeight
    @ThemedPalette var palette

    private var floatingTopInset: CGFloat { topBarHeight + 10 }
    @AppStorage(AppTheme.storageKey) private var appThemeRawValue = AppTheme.liquidGlass.rawValue
    @Environment(LocationChannelsModel.self) private var locationChannelsModel
    @Environment(PrivateConversationModel.self) private var privateConversationModel: PrivateConversationModel?
    @ObservedObject private var bridgeService: BridgeService
    #if os(iOS)
    @ObservedObject private var pushWakeupService: PushWakeupService
    private let systemPTTChannelManager: SystemPTTChannelManager
    #else
    private let pushWakeupService: PushWakeupService
    #endif
    @ObservedObject private var cashuWallet: CashuWalletStore
    @ObservedObject private var triBandRadio: TriBandRadioCoordinator
    private let crewRadarStore: CrewRadarStore
    private let locationStateManager: LocationStateManager
    private let networkActivationService: NetworkActivationService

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

    @State var showTopology = false
    #if DEBUG
    @State private var showDebugLogsSheet = false
    @State private var debugLogLevel: SecureLogger.LogLevel = SecureLogger.minimumLevel
    @State private var debugLogCount: Int = SecureLogger.bufferedEntryCount
    #endif
    @State private var showCashuWalletSheet = false
    @State private var showTriBandRadioSheet = false
    @State private var showIdentitySyncSheet = false
    #if os(iOS)
    @State private var pushWakeupEnabled = PushWakeupSettings.isEnabled()
    #if DEBUG
    @State private var pushGatewayInput = PushWakeupSettings.effectiveGatewayURL()
    #endif
    #endif
    @State private var privacyMode = PrivacyModeSettings.mode
    @State private var persistPrivateHistory = PrivacyModeSettings.persistPrivateHistory
    @State private var sendReadReceipts = PrivacyModeSettings.sendReadReceipts
    #if os(iOS)
    @State private var hideAppSwitcherScreen = PrivacyModeSettings.hideAppSwitcherScreen
    #endif
    private let pttPreferences: PTTPreferences
    @State private var hideMessagePreviews = NotificationPrivacySettings.hideMessagePreviews
    @State private var spamFilterEnabled = SpamFilterSettings.isEnabled
    @State private var customRelays = NostrRelaySettings.customRelays()
    @State private var publishesCustomRelays = NostrRelaySettings.shouldPublishCustomRelaysInDMList()
    @State private var relayInput = ""
    @State private var relayError: String?
    /// Sticky across opens: first-ever open lands on Info (the gentler
    /// introduction), and afterwards the sheet reopens wherever it was left.
    @AppStorage(AppInfoView.selectedPaneStorageKey) private var selectedPane: Pane = .info
    @State private var showPanicConfirmation = false
    @State private var showDisableTorConfirmation = false
    @State private var pendingHistoryClearAction: PendingHistoryClearAction?
    @State private var showAdvancedNetwork = false
    @AppStorage(AppLanguageSettings.overrideKey) private var languageOverride = ""
    /// The override changed this session; localization resolves at process
    /// start, so surface the restart hint.
    @State private var showLanguageRestartNote = false

    @MainActor
    init(
        services: AppViewServices? = nil,
        topologyProvider: (@MainActor () -> MeshTopologyDisplayModel)? = nil,
        onPanicWipe: (@MainActor () -> Void)? = nil,
        onClearPersistedHistory: (@MainActor () -> Void)? = nil,
        nicknameBinding: Binding<String>? = nil,
        onCommitNickname: (@MainActor () -> Void)? = nil,
        isEmbeddedInTab: Bool = false,
        navItems: [SectionNavItem<AppRootTab>] = [],
        onSelectTab: ((AppRootTab) -> Void)? = nil,
        onTripleTapPanic: (() -> Void)? = nil,
        splitLayout: ContentSplitLayout? = nil
    ) {
        let resolvedServices = services ?? .live
        _bridgeService = ObservedObject(wrappedValue: resolvedServices.bridgeService)
        #if os(iOS)
        _pushWakeupService = ObservedObject(wrappedValue: resolvedServices.pushWakeupService)
        self.systemPTTChannelManager = resolvedServices.systemPTTChannelManager
        #else
        self.pushWakeupService = resolvedServices.pushWakeupService
        #endif
        _cashuWallet = ObservedObject(wrappedValue: resolvedServices.cashuWalletStore)
        _triBandRadio = ObservedObject(wrappedValue: resolvedServices.triBandRadioCoordinator)
        self.crewRadarStore = resolvedServices.crewRadarStore
        self.locationStateManager = resolvedServices.locationStateManager
        self.networkActivationService = resolvedServices.networkActivationService
        self.pttPreferences = resolvedServices.pttPreferences
        self.topologyProvider = topologyProvider
        self.onPanicWipe = onPanicWipe
        self.onClearPersistedHistory = onClearPersistedHistory
        self.nicknameBinding = nicknameBinding
        self.onCommitNickname = onCommitNickname
        self.isEmbeddedInTab = isEmbeddedInTab
        self.navItems = navItems
        self.onSelectTab = onSelectTab
        self.onTripleTapPanic = onTripleTapPanic
        self.splitLayout = splitLayout
    }

    enum PendingHistoryClearAction: Equatable, Identifiable {
        case switchToStealth
        case disableHistoryPersistence

        var id: Self { self }
    }

    static func requiresHistoryClearConfirmation(
        currentMode: PrivacyMode,
        targetMode: PrivacyMode,
        persistPrivateHistory: Bool
    ) -> Bool {
        currentMode != .stealth && targetMode == .stealth && persistPrivateHistory
    }

    static func requiresHistoryClearConfirmationForToggle(
        currentlyPersisting: Bool,
        newValue: Bool
    ) -> Bool {
        currentlyPersisting && !newValue
    }

    static func pushRegisteredStatus(host: String) -> String {
        String(
            format: String(
                localized: "push.wakeup.status.registered",
                defaultValue: "Registered on %@",
                comment: "Status shown when background push wake-ups are registered with a gateway"
            ),
            locale: .current,
            host
        )
    }

    enum Pane: String {
        case settings
        case info
    }

    static let selectedPaneStorageKey = "appInfo.selectedPane"

    /// Overwrites the remembered pane so the next presentation opens there.
    /// `selectedPane` is sticky by design; a caller whose control promises a
    /// specific pane (e.g., the Chats nickname button opens settings) uses this so the
    /// sheet doesn't land first-time users on the Info default instead.
    static func setSelectedPane(_ pane: Pane) {
        TestEnvironment.appUserDefaults.set(pane.rawValue, forKey: selectedPaneStorageKey)
    }

    var selectedTheme: AppTheme {
        AppTheme(rawValue: appThemeRawValue) ?? .liquidGlass
    }

    var textColor: Color { palette.primary }

    var secondaryTextColor: Color { palette.secondary }

    // MARK: - Constants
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
            Group {
                if usesVerticalChromeRail {
                    VStack(spacing: 0) {
                        CompactRailTitleHeader(
                            title: String(localized: "chats.accessibility.settings", defaultValue: "Settings", comment: "Title for Settings tab")
                        )
                        .stealthTripleTapPanicWipe {
                            onTripleTapPanic?()
                        }
                        ScrollView {
                            settingsContent
                        }
                        .scrollDismissesKeyboard(.interactively)
                        .hideTopScrollEdgeEffect()
                    }
                } else {
                    splitPane(topBar: leadingBar) {
                        settingsContent
                    }
                }
            }
            .frame(width: layout.leadingWidth)
            .environment(\.topCornerClearance, cornerClearance.forLeadingPane)

            ContentColumnGap(width: layout.gapWidth)

            Group {
                if usesVerticalChromeRail {
                    ScrollView {
                        infoContent
                            .padding(.top, 4)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .hideTopScrollEdgeEffect()
                } else {
                    splitPane(topBar: trailingBar) {
                        infoContent
                    }
                }
            }
            .frame(width: layout.trailingWidth)
            .environment(\.topCornerClearance, cornerClearance.forTrailingPane)
        }
        .onReceive(NotificationCenter.default.publisher(for: PrivacyModeSettings.didChangeNotification)) { _ in
            privacyMode = PrivacyModeSettings.mode
            persistPrivateHistory = PrivacyModeSettings.persistPrivateHistory
            sendReadReceipts = PrivacyModeSettings.sendReadReceipts
            hideMessagePreviews = NotificationPrivacySettings.hideMessagePreviews
            #if os(iOS)
            hideAppSwitcherScreen = PrivacyModeSettings.hideAppSwitcherScreen
            pushWakeupEnabled = PushWakeupSettings.isEnabled()
            #endif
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
            .scrollDismissesKeyboard(.interactively)
        if theme.usesGlassChrome {
            scroll
                .contentMargins(.top, floatingTopInset, for: .scrollContent)
                .contentMargins(.top, floatingTopInset, for: .scrollIndicators)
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
                Text(Strings.Settings.tabSettings).tag(Pane.settings)
                Text(Strings.Settings.tabInfo).tag(Pane.info)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(minWidth: 156, maxWidth: 220)
            .accessibilityIdentifier("bitchat.settings.pane_picker")
        }
        .stealthTripleTapPanicWipe {
            onTripleTapPanic?()
        }

        let scrollBody = ScrollView {
            paneContent
        }
        .scrollDismissesKeyboard(.interactively)

        return Group {
            if usesVerticalChromeRail {
                VStack(spacing: 0) {
                    if selectedPane == .settings {
                        CompactRailTitleHeader(
                            title: String(localized: "chats.accessibility.settings", defaultValue: "Settings", comment: "Title for Settings tab")
                        )
                        .stealthTripleTapPanicWipe {
                            onTripleTapPanic?()
                        }
                    }
                    ScrollView {
                        paneContent
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .hideTopScrollEdgeEffect()
                }
            } else if theme.usesGlassChrome {
                scrollBody
                    .contentMargins(.top, floatingTopInset, for: .scrollContent)
                    .contentMargins(.top, floatingTopInset, for: .scrollIndicators)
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
            pushWakeupEnabled = PushWakeupSettings.isEnabled()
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
            .scrollDismissesKeyboard(.interactively)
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
        .alert(
            historyClearAlertTitle(for: pendingHistoryClearAction),
            isPresented: Binding(
                get: { pendingHistoryClearAction != nil },
                set: { isPresented in
                    if !isPresented {
                        pendingHistoryClearAction = nil
                    }
                }
            ),
            presenting: pendingHistoryClearAction
        ) { action in
            Button(role: .destructive) {
                switch action {
                case .switchToStealth:
                    applyPrivacyMode(.stealth)
                case .disableHistoryPersistence:
                    applyPersistPrivateHistory(false)
                }
                pendingHistoryClearAction = nil
            } label: {
                Text(verbatim: historyClearAlertConfirmLabel(for: action))
            }
            Button(String(localized: "common.cancel"), role: .cancel) {
                pendingHistoryClearAction = nil
            }
        } message: { action in
            Text(verbatim: historyClearAlertMessage(for: action))
        }
    }

    private func historyClearAlertTitle(for action: PendingHistoryClearAction?) -> String {
        switch action {
        case .switchToStealth:
            return String(
                localized: "app_info.privacy.switch_stealth_title",
                defaultValue: "Switch to Stealth Mode?",
                comment: "Confirmation alert title before switching to Stealth Mode and deleting saved history"
            )
        case .disableHistoryPersistence, .none:
            return String(
                localized: "app_info.privacy.disable_history_title",
                defaultValue: "Turn Off Saved Chat History?",
                comment: "Confirmation alert title before disabling encrypted chat history persistence"
            )
        }
    }

    private func historyClearAlertConfirmLabel(for action: PendingHistoryClearAction) -> String {
        switch action {
        case .switchToStealth:
            return String(
                localized: "app_info.privacy.switch_stealth_confirm",
                defaultValue: "Switch & Delete History",
                comment: "Destructive confirm button when switching to Stealth Mode"
            )
        case .disableHistoryPersistence:
            return String(
                localized: "app_info.privacy.disable_history_confirm",
                defaultValue: "Delete Saved History",
                comment: "Destructive confirm button when disabling saved chat history"
            )
        }
    }

    private func historyClearAlertMessage(for action: PendingHistoryClearAction) -> String {
        switch action {
        case .switchToStealth:
            return String(
                localized: "app_info.privacy.switch_stealth_message",
                defaultValue: "Switching to Stealth Mode permanently deletes saved encrypted private chat history and cached media on this device. Future chats stay in RAM only.",
                comment: "Explanation shown before switching to Stealth Mode"
            )
        case .disableHistoryPersistence:
            return String(
                localized: "app_info.privacy.disable_history_message",
                defaultValue: "Turning off Save Encrypted Chat History permanently deletes saved private messages and cached media on this device.",
                comment: "Explanation shown before turning off saved encrypted chat history"
            )
        }
    }

    private func applyPrivacyMode(_ newMode: PrivacyMode) {
        privacyMode = newMode
        #if os(iOS)
        let systemPTT: SystemPTTChannelManager? = systemPTTChannelManager
        #else
        let systemPTT: SystemPTTChannelManager? = nil
        #endif
        PrivacyModeSettings.applyMode(
            newMode,
            networkActivation: networkActivationService,
            systemPTT: systemPTT,
            crewRadarStore: crewRadarStore,
            locationStateManager: locationStateManager,
            pushWakeupService: pushWakeupService,
            cashuWallet: cashuWallet,
            onClearPersistedHistory: onClearPersistedHistory
        )
        persistPrivateHistory = PrivacyModeSettings.persistPrivateHistory
        PushNotificationExtensionBridge.syncPersistPrivateHistory(persistPrivateHistory)
        sendReadReceipts = PrivacyModeSettings.sendReadReceipts
        #if os(iOS)
        hideAppSwitcherScreen = PrivacyModeSettings.hideAppSwitcherScreen
        pushWakeupEnabled = PushWakeupSettings.isEnabled()
        #endif
        hideMessagePreviews = NotificationPrivacySettings.hideMessagePreviews
    }

    private func applyPersistPrivateHistory(_ enabled: Bool) {
        persistPrivateHistory = enabled
        PrivacyModeSettings.setPersistPrivateHistory(enabled)
        hideMessagePreviews = NotificationPrivacySettings.hideMessagePreviews
        #if os(iOS)
        hideAppSwitcherScreen = PrivacyModeSettings.hideAppSwitcherScreen
        #endif
        PushNotificationExtensionBridge.syncHideMessagePreviews(hideMessagePreviews)
        PushNotificationExtensionBridge.syncPersistPrivateHistory(enabled)
        if !enabled {
            onClearPersistedHistory?()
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
        .accessibilityIdentifier("bitchat.settings.pane_picker")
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

    #if os(iOS)
    @ViewBuilder
    private var pushWakeupStatusLabel: some View {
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

    private func selectLanguage(_ code: String?) {
        let previous = AppLanguageSettings.canonicalCode(languageOverride)
        let next = code.map(AppLanguageSettings.canonicalCode) ?? ""
        AppLanguageSettings.setOverride(next.isEmpty ? nil : next)
        languageOverride = next
        if next != previous {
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
    func settingsCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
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

}
