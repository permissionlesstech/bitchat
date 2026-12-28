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
    @Environment(\.appTheme) var theme
    @Environment(\.usesVerticalChromeRail) private var usesVerticalChromeRail
    @Environment(\.topCornerClearance) private var cornerClearance
    @ScaledMetric(relativeTo: .body) private var topBarHeight: CGFloat = ChromeMetrics.barHeight
    @ThemedPalette var palette

    private var floatingTopInset: CGFloat { topBarHeight + 10 }
    @AppStorage(AppTheme.storageKey) var appThemeRawValue = AppTheme.liquidGlass.rawValue
    @Environment(LocationChannelsModel.self) var locationChannelsModel
    @Environment(PrivateConversationModel.self) var privateConversationModel: PrivateConversationModel?
    let bridgeService: BridgeService
    #if os(iOS)
    let pushWakeupService: PushWakeupService
    let systemPTTChannelManager: SystemPTTChannelManager
    #else
    let pushWakeupService: PushWakeupService
    #endif
    let cashuWallet: CashuWalletStore
    let triBandRadio: TriBandRadioCoordinator
    let crewRadarStore: CrewRadarStore
    let locationStateManager: LocationStateManager
    let networkActivationService: NetworkActivationService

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
    @State var showDebugLogsSheet = false
    @State var debugLogLevel: SecureLogger.LogLevel = SecureLogger.minimumLevel
    @State var debugLogCount: Int = SecureLogger.bufferedEntryCount
    #endif
    @State var showCashuWalletSheet = false
    @State var showTriBandRadioSheet = false
    @State var showIdentitySyncSheet = false
    #if os(iOS)
    @State var pushWakeupEnabled = PushWakeupSettings.isEnabled()
    #if DEBUG
    @State var pushGatewayInput = PushWakeupSettings.effectiveGatewayURL()
    #endif
    #endif
    @State var privacyMode = PrivacyModeSettings.mode
    @State var persistPrivateHistory = PrivacyModeSettings.persistPrivateHistory
    @State var sendReadReceipts = PrivacyModeSettings.sendReadReceipts
    @State var postQuantumEnabled = PostQuantumSettings.storedEnabled()
    #if os(iOS)
    @State var hideAppSwitcherScreen = PrivacyModeSettings.hideAppSwitcherScreen
    #endif
    let pttPreferences: PTTPreferences
    @State var hideMessagePreviews = NotificationPrivacySettings.hideMessagePreviews
    @State var spamFilterEnabled = SpamFilterSettings.isEnabled
    @State var customRelays = NostrRelaySettings.customRelays()
    @State var relayInput = ""
    @State var relayError: String?
    /// Sticky across opens: first-ever open lands on Info (the gentler
    /// introduction), and afterwards the sheet reopens wherever it was left.
    @AppStorage(AppInfoView.selectedPaneStorageKey) private var selectedPane: Pane = .info
    @State var showPanicConfirmation = false
    @State var showDisableTorConfirmation = false
    @State var pendingHistoryClearAction: PendingHistoryClearAction?
    @State var showAdvancedNetwork = false
    @AppStorage(AppLanguageSettings.overrideKey) var languageOverride = ""
    /// The override changed this session; localization resolves at process
    /// start, so surface the restart hint.
    @State var showLanguageRestartNote = false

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
        self.bridgeService = resolvedServices.bridgeService
        #if os(iOS)
        self.pushWakeupService = resolvedServices.pushWakeupService
        self.systemPTTChannelManager = resolvedServices.systemPTTChannelManager
        #else
        self.pushWakeupService = resolvedServices.pushWakeupService
        #endif
        self.cashuWallet = resolvedServices.cashuWalletStore
        self.triBandRadio = resolvedServices.triBandRadioCoordinator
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
        .onReceive(NotificationCenter.default.publisher(for: PostQuantumSettings.didChangeNotification)) { _ in
            postQuantumEnabled = PostQuantumSettings.storedEnabled()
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
        .onReceive(NotificationCenter.default.publisher(for: PostQuantumSettings.didChangeNotification)) { _ in
            postQuantumEnabled = PostQuantumSettings.storedEnabled()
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

    func applyPrivacyMode(_ newMode: PrivacyMode) {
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

    func applyPersistPrivateHistory(_ enabled: Bool) {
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


    /// Unified card container matching Places, Groups, and Add Friend sheets.
    func settingsCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ThemedCard(padding: 14, spacing: 8, content: content)
    }

    /// A title+subtitle row driving an IRC-style on/off pill — the one
    /// toggle style every setting uses.
    func settingToggle(title: Text, subtitle: Text, isOn: Binding<Bool>) -> some View {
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
