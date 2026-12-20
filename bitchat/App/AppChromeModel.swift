import BitFoundation
import Combine
import CoreBluetooth
import Foundation
import Observation

@Observable
@MainActor
final class AppChromeModel {
    private(set) var hasUnreadPrivateMessages = false
    var nickname: String
    var showingFingerprintFor: PeerID?
    var isAppInfoPresented = false
    var isNoticesSheetPresented = false
    var showBluetoothAlert = false
    var bluetoothAlertMessage = ""
    var bluetoothState: CBManagerState = .unknown
    /// Tor bootstrap has stalled (network likely blocks it); drives the
    /// connectivity banner. Mirrored from `ChatViewModel.torBlocked`.
    private(set) var torBlocked = false
    /// Debounced live Tor starting/restarting state for the subtle transient
    /// banner on internet-dependent views. Mirrored from
    /// `ChatViewModel.torTransientStatus`.
    private(set) var torTransientStatus: TorTransientStatus? = nil
    var showScreenshotPrivacyWarning = false
    /// Triple-tapping the logo asks first; the dialog lives on the header.
    var showPanicConfirmation = false
    /// Mirrors `ChatViewModel.panicRecoveryBlocked` for the chrome: a wipe
    /// that did not commit must be visible, not just logged — the person who
    /// triggered it needs to know data may remain on the device.
    private(set) var panicWipeBlocked = false
    /// One-shot tab switch requested by notification tap routing (consumed by ContentView).
    var requestedRootTab: AppRootTab?
    /// One-shot friend or crew invite link opened from a URL (consumed by
    /// `PendingFriendInviteSheet`). Opening a link does not accept it: the Add
    /// Friend sheet shows it, and only that sheet's Add button accepts the invite.
    struct PendingFriendInvite: Equatable {
        let link: String
        let sceneID: UUID?
    }
    private(set) var pendingFriendInvite: PendingFriendInvite?
    struct FriendInviteConfirmation: Identifiable {
        let id = UUID()
        let link: String
    }

    /// Each window or sheet owns its own confirmation, including the time
    /// between consuming a link and presenting the sheet.
    private(set) var activeFriendInviteConfirmations: Set<UUID> = []
    /// The Bluetooth alert does not open while an invite link waits or its sheet
    /// is open. iOS cannot show both: it closes the sheet, or it refuses to open
    /// the sheet while the alert closes. Either way the link is lost.
    var isFriendInviteHoldingAlerts: Bool {
        pendingFriendInvite != nil || !activeFriendInviteConfirmations.isEmpty
    }
    /// Monotonic token incremented when notification routing needs to dismiss
    /// a modal overlay (such as the Walkie-Talkie sheet) before presenting a target.
    private(set) var dismissWalkieTalkieToken: UInt = 0
    /// Monotonic token incremented when a geohash notification/deep link needs
    /// to enter a Place room and ensure it switches from Feed back to Chat.
    private(set) var requestPlaceChatModeToken: UInt = 0
    /// One-shot Place channel requested by a geohash deep link or in-app link
    /// (consumed by ContentView so re-opening the active geohash still enters the room).
    private(set) var requestedPlaceChannel: GeohashChannel?
    /// Monotonic token incremented on every panic wipe so decentralized modal
    /// hosts (`ImagePreviewHostModifier`, timeline sender-profile sheets) tear
    /// down synchronously even when unbound or inside secondary windows.
    private(set) var panicResetToken: UInt = 0
    /// Lowercased geohash of the Places Chat currently visible on screen
    /// (`selectedTab == .places`, chat mode, and no DM sheet covering it); `nil`
    /// whenever another root tab, Place Feed, Places list, or DM is visible.
    var visibleGeohashChat: String?

    #if os(iOS)
    /// Live probe returning whether the book-split layout currently reveals a
    /// location surface (Places directory/globe, Place chat, or Place feed),
    /// or `nil` when in single-column mode.
    @ObservationIgnored private var splitLayoutScreenshotProbe: (@MainActor () -> Bool?)?

    var splitLayoutShowsLocation: Bool? {
        splitLayoutScreenshotProbe?()
    }

    func setSplitLayoutScreenshotProbe(_ probe: (@MainActor () -> Bool?)?) {
        splitLayoutScreenshotProbe = probe
    }
    #endif

    @ObservationIgnored private let chatViewModel: ChatViewModel
    @ObservationIgnored private let onPanicWipe: () -> Void
    /// Adds a crew link's inviter as a favorite. Set by `AppRuntime`.
    @ObservationIgnored var acceptCrewInvite: (@MainActor (CrewInvite) -> Void)?
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    /// Per-window panic preparation hooks (voice capture + per-window composer
    /// draft). Keyed by window ID so closing one macOS window does not clear
    /// another window's hook.
    @ObservationIgnored private var panicPreparations: [UUID: @MainActor () -> Void] = [:]

    /// Bulletin-board coordinator, created on first use of the board sheet.
    @ObservationIgnored private(set) lazy var boardManager = BoardManager(transport: chatViewModel.meshService)

    init(
        chatViewModel: ChatViewModel,
        privateInboxModel: PrivateInboxModel,
        onPanicWipe: @escaping () -> Void = {}
    ) {
        self.chatViewModel = chatViewModel
        self.onPanicWipe = onPanicWipe
        self.nickname = chatViewModel.nickname
        self.hasUnreadPrivateMessages = !privateInboxModel.unreadPeerIDs.isEmpty
        self.showBluetoothAlert = chatViewModel.showBluetoothAlert
        self.bluetoothAlertMessage = chatViewModel.bluetoothAlertMessage
        self.bluetoothState = chatViewModel.bluetoothState
        self.torBlocked = chatViewModel.torBlocked
        self.torTransientStatus = chatViewModel.torTransientStatus
        self.panicWipeBlocked = chatViewModel.panicRecoveryBlocked

        bind(privateInboxModel: privateInboxModel)
    }

    func setNickname(_ nickname: String) {
        if !chatViewModel.nickname.utf8.elementsEqual(nickname.utf8) {
            chatViewModel.nickname = nickname
        }
        if !self.nickname.utf8.elementsEqual(chatViewModel.nickname.utf8) {
            self.nickname = chatViewModel.nickname
        }
    }

    func validateAndSaveNickname() {
        chatViewModel.validateAndSaveNickname()
        if !nickname.utf8.elementsEqual(chatViewModel.nickname.utf8) {
            nickname = chatViewModel.nickname
        }
    }

    func showFingerprint(for peerID: PeerID) {
        showingFingerprintFor = peerID
    }

    func clearFingerprint() {
        showingFingerprintFor = nil
    }

    func dismissBluetoothAlert() {
        showBluetoothAlert = false
        if chatViewModel.showBluetoothAlert {
            chatViewModel.showBluetoothAlert = false
        }
    }

    /// Presents the App Info sheet. Pass a pane when the launching control
    /// promises one (e.g., the Chats nickname button opens settings); nil keeps the
    /// sheet's own sticky last-used pane.
    func presentAppInfo(pane: AppInfoView.Pane? = nil) {
        if let pane {
            AppInfoView.setSelectedPane(pane)
        }
        isAppInfoPresented = true
    }

    func presentNotices() {
        isNoticesSheetPresented = true
    }

    func requestRootTab(_ tab: AppRootTab) {
        requestedRootTab = tab
    }

    func consumeRequestedRootTab() -> AppRootTab? {
        defer { requestedRootTab = nil }
        return requestedRootTab
    }

    func requestFriendInviteConfirmation(_ link: String, sceneID: UUID? = nil) {
        pendingFriendInvite = PendingFriendInvite(link: link, sceneID: sceneID)
    }

    func beginPendingFriendInviteConfirmation(sceneID: UUID? = nil, isKeyWindow: Bool = true) -> FriendInviteConfirmation? {
        guard let pendingFriendInvite else { return nil }
        if let target = pendingFriendInvite.sceneID {
            guard target == sceneID else { return nil }
        } else {
            // Notification links have no receiving scene; use the focused window.
            guard isKeyWindow else { return nil }
        }
        let confirmation = FriendInviteConfirmation(link: pendingFriendInvite.link)
        activeFriendInviteConfirmations.insert(confirmation.id)
        self.pendingFriendInvite = nil
        return confirmation
    }

    func endFriendInviteConfirmation(_ id: UUID) {
        activeFriendInviteConfirmations.remove(id)
    }

    func dismissWalkieTalkie() {
        dismissWalkieTalkieToken &+= 1
    }

    func requestPlaceChatMode(for channel: GeohashChannel) {
        requestedPlaceChannel = channel
        requestPlaceChatModeToken &+= 1
    }

    func consumeRequestedPlaceChannel() -> GeohashChannel? {
        defer { requestedPlaceChannel = nil }
        return requestedPlaceChannel
    }

    /// Builds the mesh topology map model from the transport's gossiped
    /// graph plus the live nickname table. Unknown nodes (heard about via a
    /// neighbor claim but never announced to us) fall back to a short ID.
    func meshTopologyDisplayModel() -> MeshTopologyDisplayModel {
        let mesh = chatViewModel.meshService
        guard let diagnostics = mesh as? MeshDiagnosing,
              let snapshot = diagnostics.currentMeshTopology() else { return .empty }
        let nicknames = mesh.getPeerNicknames()

        let nodes = snapshot.nodes.map { peerID -> MeshTopologyDisplayModel.Node in
            let isSelf = peerID == snapshot.localPeerID
            let label: String
            if isSelf {
                label = chatViewModel.nickname
            } else {
                label = nicknames[peerID] ?? "\(peerID.id.prefix(8))…"
            }
            return MeshTopologyDisplayModel.Node(id: peerID.id, label: label, isSelf: isSelf)
        }
        let edges = snapshot.edges.map { ($0.a.id, $0.b.id) }
        return MeshTopologyDisplayModel(nodes: nodes, edges: edges)
    }

    func triggerScreenshotPrivacyWarning() {
        showScreenshotPrivacyWarning = true
    }

    func clearPersistedPrivateHistory() {
        chatViewModel.clearPersistedPrivateHistory()
    }

    func buildMyFriendInvite() -> FriendInvite? {
        chatViewModel.buildMyFriendInvite()
    }

    func acceptFriendInvite(from rawText: String) -> Result<PeerID, FriendInviteError> {
        if let invite = FriendInvite.parse(from: rawText) {
            return chatViewModel.acceptFriendInvite(invite)
        }
        if let crewInvite = CrewInvite.parse(from: rawText), let acceptCrewInvite {
            acceptCrewInvite(crewInvite)
            return .success(PeerID(hexData: crewInvite.inviterNoisePublicKey))
        }
        return .failure(.invalidLink)
    }

    func setPanicPreparation(_ preparation: (@MainActor () -> Void)?, id: UUID) {
        if let preparation {
            panicPreparations[id] = preparation
        } else {
            panicPreparations.removeValue(forKey: id)
        }
    }

    func setLocalMediaWipePreparation(_ preparation: (@MainActor () -> Void)?, id: UUID) {
        chatViewModel.setLocalMediaWipePreparation(preparation, id: id)
    }

    /// Entry point for the header triple-tap: confirm before destroying.
    /// The Settings-pane button has always confirmed; the gesture now goes
    /// through the same dialog so a mis-tap can't wipe the device.
    func requestPanicWipe() {
        showPanicConfirmation = true
    }

    func panicClearAllData() {
        // A wipe invalidates everything on screen, and its outcome must be
        // visible: the success message and the failed-wipe banner both live
        // on the root timeline, so a sheet left up (the App Info danger-zone
        // path keeps its sheet presented) would hide the one signal that says
        // whether the wipe worked.
        isAppInfoPresented = false
        isNoticesSheetPresented = false
        showingFingerprintFor = nil
        requestedRootTab = nil
        requestedPlaceChannel = nil
        panicResetToken &+= 1
        pendingFriendInvite = nil
        activeFriendInviteConfirmations.removeAll()

        for preparation in panicPreparations.values {
            preparation()
        }
        onPanicWipe()
        chatViewModel.panicClearAllData()
    }

    private func bind(privateInboxModel: PrivateInboxModel) {
        privateInboxModel.unreadConversationsPublisher
            .map { ids in
                ids.contains { id in
                    if case .direct = id { return true }
                    return false
                }
            }
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hasUnread in
                guard let self, self.hasUnreadPrivateMessages != hasUnread else { return }
                self.hasUnreadPrivateMessages = hasUnread
            }
            .store(in: &cancellables)

        chatViewModel.nicknamePublisher
            .removeDuplicates(by: { $0.utf8.elementsEqual($1.utf8) })
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] canonical in
                guard let self, !self.nickname.utf8.elementsEqual(canonical.utf8) else { return }
                self.nickname = canonical
            }
            .store(in: &cancellables)
        // Omit upstream `.removeDuplicates()` because alert dismissal clears
        // `showBluetoothAlert` locally; consecutive alertable radio states
        // (e.g. `.poweredOff` -> `.unauthorized`) must still re-present.
        chatViewModel.$showBluetoothAlert
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] showAlert in
                guard let self, self.showBluetoothAlert != showAlert else { return }
                self.showBluetoothAlert = showAlert
            }
            .store(in: &cancellables)
        mirror(chatViewModel.$bluetoothAlertMessage, to: \.bluetoothAlertMessage)
        mirror(chatViewModel.$bluetoothState, to: \.bluetoothState)
        mirror(chatViewModel.$torBlocked, to: \.torBlocked)
        mirror(chatViewModel.$torTransientStatus, to: \.torTransientStatus)
        mirror(chatViewModel.$panicRecoveryBlocked, to: \.panicWipeBlocked)
    }

    private func mirror<Value: Equatable>(
        _ publisher: Published<Value>.Publisher,
        to keyPath: ReferenceWritableKeyPath<AppChromeModel, Value>
    ) {
        publisher
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                guard let self, self[keyPath: keyPath] != value else { return }
                self[keyPath: keyPath] = value
            }
            .store(in: &cancellables)
    }
}
