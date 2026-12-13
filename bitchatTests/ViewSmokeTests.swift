import Combine
import Testing
import Foundation
import SwiftUI
import CoreGraphics
import AVFoundation
#if os(iOS)
import UIKit
#else
import AppKit
#endif
import BitFoundation
@testable import bitchat

@MainActor
private func makeSmokeViewModel() -> (viewModel: ChatViewModel, transport: MockTransport, identityManager: MockIdentityManager) {
    let keychain = MockKeychain()
    let keychainHelper = MockKeychainHelper()
    let idBridge = NostrIdentityBridge(keychain: keychainHelper)
    let identityManager = MockIdentityManager(keychain)
    let transport = MockTransport()
    let defaults = UserDefaults(suiteName: "ViewSmokeTests.ud.\(UUID().uuidString)")!

    let viewModel = ChatViewModel(
        keychain: keychain,
        idBridge: idBridge,
        identityManager: identityManager,
        transport: transport,
        locationManager: makeSmokeLocationManager(),
        userDefaults: defaults,
        panicMediaWipe: {}
    )

    return (viewModel, transport, identityManager)
}

@MainActor
private struct SmokeFeatureModels {
    let publicChatModel: PublicChatModel
    let appChromeModel: AppChromeModel
    let locationChannelsModel: LocationChannelsModel
    let privateInboxModel: PrivateInboxModel
    let privateConversationModel: PrivateConversationModel
    let verificationModel: VerificationModel
    let conversationUIModel: ConversationUIModel
    let composerAutocompleteModel: ComposerAutocompleteModel
    let peerListModel: PeerListModel
    let boardAlertsModel: BoardAlertsModel
    let sharedContentImportModel: SharedContentImportModel

    var environmentModels: AppEnvironmentModels {
        AppEnvironmentModels(
            publicChatModel: publicChatModel,
            privateInboxModel: privateInboxModel,
            privateConversationModel: privateConversationModel,
            verificationModel: verificationModel,
            conversationUIModel: conversationUIModel,
            composerAutocompleteModel: composerAutocompleteModel,
            locationChannelsModel: locationChannelsModel,
            peerListModel: peerListModel,
            appChromeModel: appChromeModel,
            boardAlertsModel: boardAlertsModel,
            sharedContentImportModel: sharedContentImportModel
        )
    }
}

@MainActor
private func makeSmokeLocationManager() -> LocationChannelManager {
    let suiteName = "ViewSmokeTests.\(UUID().uuidString)"
    let storage = UserDefaults(suiteName: suiteName) ?? .standard
    storage.removePersistentDomain(forName: suiteName)
    return LocationChannelManager(storage: storage)
}

@MainActor
private func makeSmokeFeatureModels(for viewModel: ChatViewModel) -> SmokeFeatureModels {
    let conversations = viewModel.conversations
    let publicChatModel = PublicChatModel(conversations: conversations)
    let locationChannelsModel = LocationChannelsModel(manager: viewModel.locationManager)
    let privateInboxModel = PrivateInboxModel(conversations: conversations)
    let appChromeModel = AppChromeModel(
        chatViewModel: viewModel,
        privateInboxModel: privateInboxModel
    )
    let privateConversationModel = PrivateConversationModel(
        chatViewModel: viewModel,
        conversations: conversations,
        locationChannelsModel: locationChannelsModel
    )
    let verificationModel = VerificationModel(
        chatViewModel: viewModel,
        privateConversationModel: privateConversationModel
    )
    let conversationUIModel = ConversationUIModel(
        chatViewModel: viewModel,
        privateConversationModel: privateConversationModel,
        conversations: conversations
    )
    let composerAutocompleteModel = ComposerAutocompleteModel(chatViewModel: viewModel)
    let peerListModel = PeerListModel(
        chatViewModel: viewModel,
        conversations: conversations,
        locationChannelsModel: locationChannelsModel
    )

    let boardAlertsModel = BoardAlertsModel(
        arrivals: Empty(completeImmediately: false).eraseToAnyPublisher(),
        dependencies: BoardAlertsModel.Dependencies(
            isOwnPost: { _ in false },
            emitSystemLine: { _, _ in }
        )
    )

    return SmokeFeatureModels(
        publicChatModel: publicChatModel,
        appChromeModel: appChromeModel,
        locationChannelsModel: locationChannelsModel,
        privateInboxModel: privateInboxModel,
        privateConversationModel: privateConversationModel,
        verificationModel: verificationModel,
        conversationUIModel: conversationUIModel,
        composerAutocompleteModel: composerAutocompleteModel,
        peerListModel: peerListModel,
        boardAlertsModel: boardAlertsModel,
        sharedContentImportModel: SharedContentImportModel(store: nil)
    )
}

@MainActor
private func installSmokeEnvironment<V: View>(
    _ view: V,
    featureModels: SmokeFeatureModels
) -> some View {
    view.installAppEnvironment(featureModels.environmentModels)
}

@MainActor
private struct ContentPeopleSheetHarness: View {
    let draftModel = ComposerDraftModel()
    @State private var showSidebar = true
    @State private var windowCountPrivate: [PeerID: Int] = [:]
    @State private var isAtBottomPrivate = true
    @State private var voiceRecordingVM = VoiceRecordingViewModel()
    @FocusState private var isTextFieldFocused: Bool
    @State private var mediaPickerMode: MediaPickerMode?

    var body: some View {
        ContentPeopleSheetView(
            showSidebar: $showSidebar,
            draftModel: draftModel,
            windowCountPrivate: $windowCountPrivate,
            isAtBottomPrivate: $isAtBottomPrivate,
            isTextFieldFocused: $isTextFieldFocused,
            voiceRecordingVM: voiceRecordingVM,
            headerHeight: 44,
            onSendMessage: {},
            mediaPickerMode: $mediaPickerMode
        )
    }
}

@MainActor
@discardableResult
private func mount<V: View>(_ view: V) -> AnyObject {
    #if os(iOS)
    let host = UIHostingController(rootView: view)
    _ = host.view
    host.view.setNeedsLayout()
    host.view.layoutIfNeeded()
    return host
    #else
    let host = NSHostingView(rootView: view)
    host.layoutSubtreeIfNeeded()
    _ = host.fittingSize
    return host
    #endif
}

private func makeSnapshot(
    peerID: PeerID,
    nickname: String,
    connected: Bool = true,
    noiseByte: UInt8
) -> TransportPeerSnapshot {
    TransportPeerSnapshot(
        peerID: peerID,
        nickname: nickname,
        isConnected: connected,
        noisePublicKey: Data(repeating: noiseByte, count: 32),
        lastSeen: Date()
    )
}

private func makeCGImage() throws -> CGImage {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let context = try #require(
        CGContext(
            data: nil,
            width: 8,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    )
    context.setFillColor(CGColor(red: 0.1, green: 0.7, blue: 0.2, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    return try #require(context.makeImage())
}

private func makeTemporaryAudioURL() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
        .appendingPathExtension("caf")
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    let frameCount: AVAudioFrameCount = 1_600
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
    buffer.frameLength = frameCount
    let channel = try #require(buffer.floatChannelData?[0])
    for index in 0..<Int(frameCount) {
        channel[index] = sinf(Float(index) * 0.2) * 0.5
    }

    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    try file.write(from: buffer)
    return url
}

private func makeTemporaryImageURL() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
        .appendingPathExtension("png")
    let image = try makeCGImage()
    #if os(iOS)
    let data = try #require(UIImage(cgImage: image).pngData())
    #else
    let rep = NSBitmapImageRep(cgImage: image)
    let data = try #require(rep.representation(using: .png, properties: [:]))
    #endif
    try data.write(to: url)
    return url
}

@Suite("View Smoke Tests", .serialized)
@MainActor
struct ViewSmokeTests {
    #if os(iOS)
    @Test("Places filtering and chat navigation fit the same compact header")
    func compactSearchHeaders() {
        let feed = ChatSearchBar.feedFilter(query: .constant("meetup"), onClose: {})
        let chat = ChatSearchBar(
            query: .constant("meetup"), matchCount: 2, activeMatchIndex: 0,
            onPrevious: {}, onNext: {}, onClose: {}
        )
        let compact = CGSize(width: 320, height: 200)
        let feedSize = UIHostingController(rootView: feed).sizeThatFits(in: compact)
        let chatSize = UIHostingController(rootView: chat).sizeThatFits(in: compact)
        #expect(feedSize.height > 0)
        #expect(feedSize.height == chatSize.height)
        #expect(feedSize.width <= compact.width)
        #expect(chatSize.width <= compact.width)

        #if compiler(>=6.2)
        let host = UIHostingController(rootView: VStack(spacing: 0) {
            feed
            chat
        })
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: .zero)
        window.frame = CGRect(x: 0, y: 0, width: compact.width, height: feedSize.height + chatSize.height)
        host.safeAreaRegions = []
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        let screenshot = UIGraphicsImageRenderer(bounds: host.view.bounds).pngData { _ in
            let rendered = host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            #expect(rendered)
        }
        Attachment.record(screenshot, named: "places-and-chat-search.png")
        #endif
    }
    #endif

    @Test
    func fingerprintView_renders_verifiedAndPendingStates() async {
        let (viewModel, transport, _) = makeSmokeViewModel()
        let featureModels = makeSmokeFeatureModels(for: viewModel)
        let verifiedPeer = PeerID(str: "0102030405060708")
        let pendingPeer = PeerID(str: "1112131415161718")
        let verifiedFingerprint = String(repeating: "ab", count: 32)

        transport.peerFingerprints[verifiedPeer] = verifiedFingerprint
        transport.peerFingerprints[pendingPeer] = nil
        transport.updatePeerSnapshots([
            makeSnapshot(peerID: verifiedPeer, nickname: "Alice", noiseByte: 0x11),
            makeSnapshot(peerID: pendingPeer, nickname: "Bob", noiseByte: 0x22)
        ])
        try? await Task.sleep(nanoseconds: 50_000_000)

        viewModel.verifiedFingerprints.insert(verifiedFingerprint)

        let verifiedView = installSmokeEnvironment(
            ContactDetailSheet(
                peerID: verifiedPeer,
                conversationPeerID: verifiedPeer,
                isInDirectChat: true
            ),
            featureModels: featureModels
        )
        let pendingView = installSmokeEnvironment(
            ContactDetailSheet(
                peerID: pendingPeer,
                conversationPeerID: nil,
                fallbackDisplayName: "Bob",
                actions: ContactDetailActions(
                    onDirectMessage: {},
                    onMention: { _ in },
                    onHug: { _ in },
                    onSlap: { _ in }
                )
            ),
            featureModels: featureModels
        )
        let bridgedPeer = PeerID(str: "bridge:0102030405060708")
        let bridgedSummary = featureModels.privateConversationModel.contactProfileSummary(
            for: bridgedPeer,
            fallbackDisplayName: "BridgeAlice"
        )
        let bridgedView = installSmokeEnvironment(
            ContactDetailSheet(
                peerID: bridgedPeer,
                conversationPeerID: nil,
                fallbackDisplayName: "BridgeAlice",
                actions: ContactDetailActions(onMention: { _ in })
            ),
            featureModels: featureModels
        )

        _ = mount(verifiedView)
        _ = mount(pendingView)
        _ = mount(bridgedView)

        #expect(viewModel.verifiedFingerprints.contains(verifiedFingerprint))
        #expect(bridgedSummary.isBridgedPeer)
        #expect(!bridgedSummary.canDirectMessage)
        #expect(!bridgedSummary.canBlock)
        #expect(bridgedSummary.displayName == "BridgeAlice")

        featureModels.verificationModel.setLocalPetname("PrivateAlias", for: verifiedPeer)
        let aliasedSummary = featureModels.privateConversationModel.contactProfileSummary(
            for: verifiedPeer,
            fallbackDisplayName: "Alice"
        )
        #expect(aliasedSummary.displayName == "PrivateAlias")
        #expect(aliasedSummary.mentionName == "Alice")
    }

    @Test
    func verificationViews_renderCoreBranches() throws {
        let (viewModel, transport, _) = makeSmokeViewModel()
        let featureModels = makeSmokeFeatureModels(for: viewModel)
        let peerID = PeerID(str: "2122232425262728")
        let fingerprint = String(repeating: "cd", count: 32)
        var isPresented = true

        transport.peerFingerprints[peerID] = fingerprint
        transport.updatePeerSnapshots([makeSnapshot(peerID: peerID, nickname: "Verifier", noiseByte: 0x33)])
        featureModels.privateConversationModel.openConversation(for: peerID)
        viewModel.verifiedFingerprints.insert(fingerprint)

        let myQR = MyQRView(qrString: "bitchat://verify?name=alice&npub=npub1test")
        let qrCode = QRCodeImage(data: "bitchat://verify?hello=world", size: 96)

        _ = mount(myQR)
        _ = mount(qrCode)
        _ = mount(
            VerificationSheetView(
                isPresented: Binding(
                    get: { isPresented },
                    set: { isPresented = $0 }
                )
            )
            .environment(featureModels.verificationModel)
        )
    }

    @Test
    func meshPeerList_renders_emptyAndPopulatedStates() async {
        let (viewModel, transport, identityManager) = makeSmokeViewModel()
        let featureModels = makeSmokeFeatureModels(for: viewModel)
        let connectedPeer = PeerID(str: "3132333435363738")
        let blockedPeer = PeerID(str: "4142434445464748")
        let blockedFingerprint = String(repeating: "ef", count: 32)

        _ = mount(
            MeshPeerList(
                onTapPeer: { _ in },
                onShowFingerprint: { _ in }
            )
            .environment(featureModels.peerListModel)
        )
        _ = MeshPeerList(
            onTapPeer: { _ in },
            onShowFingerprint: { _ in }
        )
        .environment(featureModels.peerListModel)

        transport.peerFingerprints[blockedPeer] = blockedFingerprint
        identityManager.setBlocked(blockedFingerprint, isBlocked: true)
        transport.updatePeerSnapshots([
            makeSnapshot(peerID: connectedPeer, nickname: "Alice", noiseByte: 0x44),
            makeSnapshot(peerID: blockedPeer, nickname: "Mallory", noiseByte: 0x55)
        ])
        try? await Task.sleep(nanoseconds: 50_000_000)
        viewModel.markPrivateChatUnread(blockedPeer)

        _ = mount(
            MeshPeerList(
                onTapPeer: { _ in },
                onShowFingerprint: { _ in }
            )
            .environment(featureModels.peerListModel)
        )
        _ = mount(
            MeshPeerList(
                onTapPeer: { _ in },
                onShowFingerprint: { _ in },
                searchQuery: "ali"
            )
            .environment(featureModels.peerListModel)
        )
        _ = mount(
            GroupChatList(
                groups: [
                    GroupChatRow(
                        peerID: PeerID(str: "group_smoke_1"),
                        name: "crew",
                        memberCount: 3,
                        isCreator: true,
                        hasUnread: true
                    )
                ],
                onTapGroup: { _ in },
                searchQuery: ""
            )
        )
        _ = mount(
            RecentChatList(
                chats: [
                    RecentChatRow(
                        peerID: connectedPeer,
                        displayName: "Alice#1a2b",
                        hasUnread: true,
                        lastActivity: Date()
                    )
                ],
                onTapChat: { _ in },
                searchQuery: ""
            )
            .environment(featureModels.peerListModel)
        )

        #expect(PeopleRowMetrics.minRowHeight >= 44)
        #expect(viewModel.hasUnreadMessages(for: blockedPeer))
    }

    @Test
    func commandSuggestionsAndLocationViews_render() {
        let (viewModel, _, _) = makeSmokeViewModel()
        let featureModels = makeSmokeFeatureModels(for: viewModel)
        let channel = GeohashChannel(level: .city, geohash: "u4pruy")
        var messageText = "/f"

        featureModels.locationChannelsModel.select(.location(channel))

        _ = mount(
            CommandSuggestionsView(
                messageText: Binding(
                    get: { messageText },
                    set: { messageText = $0 }
                )
            )
            .environment(featureModels.privateConversationModel)
            .environment(featureModels.locationChannelsModel)
        )

        #expect(messageText == "/f")
        featureModels.locationChannelsModel.select(.mesh)
        featureModels.locationChannelsModel.endLiveRefresh()
    }

    @Test
    func noticesView_rendersEmptyAndPopulatedMeshBoard() async throws {
        let (viewModel, transport, _) = makeSmokeViewModel()
        let now = Date()
        let store = BoardStore(persistsToDisk: false, fileURL: nil, now: { now })
        let board = BoardManager(
            transport: transport,
            store: store,
            now: { now },
            publishToNostr: { _, _, _, _, _ in nil },
            deleteFromNostr: { _, _ in }
        )

        _ = mount(
            NoticesView(
                senderNickname: viewModel.nickname,
                board: board
            )
        )
        #expect(board.posts(forGeohash: "").isEmpty)

        let postID = Data(repeating: 0x42, count: BoardWireConstants.postIDLength)
        let signingKey = transport.noiseSigningPublicKeyData()
        let createdAt = UInt64(now.timeIntervalSince1970 * 1000)
        let expiresAt = createdAt + 3_600_000
        let signingBytes = BoardPostPacket.signingBytes(
            postID: postID,
            geohash: "",
            content: "mesh notice",
            authorSigningKey: signingKey,
            authorNickname: viewModel.nickname,
            createdAt: createdAt,
            expiresAt: expiresAt,
            flags: BoardPostPacket.urgentFlag
        )
        let signature = try #require(transport.noiseSignData(signingBytes))
        let post = BoardPostPacket(
            postID: postID,
            geohash: "",
            content: "mesh notice",
            authorSigningKey: signingKey,
            authorNickname: viewModel.nickname,
            createdAt: createdAt,
            expiresAt: expiresAt,
            flags: BoardPostPacket.urgentFlag,
            signature: signature
        )
        let wire = BoardWire.post(post)
        let packet = BitchatPacket(
            type: MessageType.boardPost.rawValue,
            senderID: Data(repeating: 0x01, count: 8),
            recipientID: nil,
            timestamp: createdAt,
            payload: wire.encode(),
            signature: nil,
            ttl: 3
        )
        _ = store.ingest(wire, packet: packet)
        #expect(await TestHelpers.waitUntil { board.posts(forGeohash: "").count == 1 })

        _ = mount(
            NoticesView(
                senderNickname: viewModel.nickname,
                board: board
            )
        )
    }

    @Test
    func appInfoAndComponentViews_render() {
        let feature = AppInfoFeatureInfo(
            icon: "lock.fill",
            title: "app_info.privacy.title",
            description: "app_info.features.encryption.description"
        )

        // AppInfoView's settings pane reads LocationChannelsModel from the
        // environment, so it can only render mounted with one installed.
        let appInfo = AppInfoView()
            .environment(LocationChannelsModel(manager: makeSmokeLocationManager()))
        let header = SectionHeader("app_info.features.title")
        let featureRow = FeatureRow(info: feature)
        let paymentCashu = PaymentChipView(paymentType: .cashu("cashuA_test-token"))
        let paymentLightning = PaymentChipView(paymentType: .lightning("lightning:lnbc1test"))

        // SwiftUI supplies state and environment only to mounted views.
        let statuses: [DeliveryStatus] = [
            .notSentYet, .sending, .carried, .sent,
            .delivered(to: "Alice", at: Date()), .read(by: "Alice", at: Date()),
            .failed(reason: "offline"), .partiallyDelivered(reached: 2, total: 3)
        ]
        for status in statuses {
            _ = mount(DeliveryStatusView(status: status))
            #expect(!status.bitchatDescription.isEmpty)
        }
        _ = mount(appInfo)
        _ = mount(header)
        _ = mount(featureRow)
        _ = mount(paymentCashu)
        _ = mount(paymentLightning)

        #expect(PaymentChipView.PaymentType.cashu("cashuA_test-token").url?.scheme == "cashu")
        #expect(PaymentChipView.PaymentType.cashu("https://example.com/cashu").url?.absoluteString == "https://example.com/cashu")
        #expect(PaymentChipView.PaymentType.lightning("lightning:lnbc1test").url?.scheme == "lightning")
    }

    @Test
    func contentShellViews_renderPublicAndPrivateBranches() async {
        let (viewModel, transport, _) = makeSmokeViewModel()
        let featureModels = makeSmokeFeatureModels(for: viewModel)
        let peerID = PeerID(str: "5152535455565758")

        transport.updatePeerSnapshots([
            makeSnapshot(peerID: peerID, nickname: "Alice", noiseByte: 0x66)
        ])
        try? await Task.sleep(nanoseconds: 50_000_000)

        // ContentView + people sheet must mount with the full feature-model
        // set (peerList / publicChat / privateInbox included). Missing any of
        // those crashes the NavigationStack sheet on some iOS versions (#1558).
        _ = mount(installSmokeEnvironment(ContentView(), featureModels: featureModels))
        _ = mount(installSmokeEnvironment(ContentPeopleSheetHarness(), featureModels: featureModels))

        featureModels.privateConversationModel.openConversation(for: peerID)
        try? await Task.sleep(nanoseconds: 50_000_000)

        _ = mount(installSmokeEnvironment(ContentPeopleSheetHarness(), featureModels: featureModels))

        #expect(featureModels.privateConversationModel.selectedPeerID == peerID)
        #expect(featureModels.privateConversationModel.selectedHeaderState?.headerPeerID == peerID)
    }

    @Test("Root Bluetooth alert waits for notices sheet")
    func rootBluetoothAlertGuard_includesHeaderSheets() {
        #expect(!ContentRootModalPresentationState().hasPresentation)
        #expect(
            ContentRootModalPresentationState(
                isNoticesSheetPresented: true
            ).hasPresentation
        )
    }

    @Test("People-sheet Bluetooth alert waits for local verification sheet")
    func peopleSheetBluetoothAlertGuard_includesVerificationSheet() {
        #expect(!ContentPeopleSheetModalPresentationState().hasPresentation)
        #expect(
            ContentPeopleSheetModalPresentationState(
                isVerificationSheetPresented: true
            ).hasPresentation
        )
    }

    @Test("Bluetooth alerts wait for the voice recording error alert")
    func bluetoothAlertGuards_includeVoiceAlert() {
        #expect(
            ContentRootModalPresentationState(
                isVoiceAlertPresented: true
            ).hasPresentation
        )
        #expect(
            ContentPeopleSheetModalPresentationState(
                isVoiceAlertPresented: true
            ).hasPresentation
        )
    }

    @Test("Root Bluetooth alert waits for screenshot privacy alert")
    @MainActor
    func rootBluetoothAlertGuard_tracksScreenshotPrivacyState() {
        let (viewModel, _, _) = makeSmokeViewModel()
        let featureModels = makeSmokeFeatureModels(for: viewModel)

        #expect(
            !ContentRootModalPresentationState(
                appChromeModel: featureModels.appChromeModel
            ).hasPresentation
        )

        featureModels.appChromeModel.showScreenshotPrivacyWarning = true

        #expect(
            ContentRootModalPresentationState(
                appChromeModel: featureModels.appChromeModel
            ).hasPresentation
        )
    }

    @Test("People-sheet Bluetooth alert waits for legacy media consent")
    @MainActor
    func peopleSheetBluetoothAlertGuard_tracksLegacyConsentState() async {
        let (viewModel, _, _) = makeSmokeViewModel()
        let featureModels = makeSmokeFeatureModels(for: viewModel)

        #expect(
            !ContentPeopleSheetModalPresentationState(
                legacyPrivateMediaConsentRequest:
                    featureModels.conversationUIModel
                        .legacyPrivateMediaConsentRequest
            ).hasPresentation
        )

        viewModel.enqueueLegacyPrivateMediaConsent(
            for: PeerID(str: "5152535455565758"),
            transferId: "legacy-consent-transfer",
            messageID: "legacy-consent-message"
        ) { _ in }
        defer { viewModel.cancelAllLegacyPrivateMediaConsents() }

        let consentPropagated = await TestHelpers.waitUntil {
            featureModels.conversationUIModel
                .legacyPrivateMediaConsentRequest != nil
        }
        #expect(
            consentPropagated
        )
        #expect(
            ContentPeopleSheetModalPresentationState(
                legacyPrivateMediaConsentRequest:
                    featureModels.conversationUIModel
                        .legacyPrivateMediaConsentRequest
            ).hasPresentation
        )
    }

    @Test("Share-import alert participates in root and people-sheet modal guards")
    @MainActor
    func shareImportAlertGuards_preventRootAndSheetModalCollisions() throws {
        #expect(
            ContentRootModalPresentationState(
                isShareImportAlertPresented: true
            ).hasPresentation
        )
        #expect(
            ContentRootModalPresentationState(
                isAuxiliarySheetPresented: true
            ).hasPresentation
        )
        #expect(
            ContentPeopleSheetModalPresentationState(
                isShareImportAlertPresented: true
            ).hasPresentation
        )

        let (viewModel, _, _) = makeSmokeViewModel()
        let defaultsSuite = "ViewSmokeTests.shareImport.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }
        let store = SharedContentStore(
            defaults: defaults,
            keyStore: InMemorySharedContentKeyStore(scope: defaultsSuite)
        )
        let url = try #require(URL(string: "https://music.apple.com/fr/album/believe/73273758?i=73273491"))
        try store.stage(SharedContentPayload(kind: .url, content: url.absoluteString, title: "Believe"))

        let baseModels = makeSmokeFeatureModels(for: viewModel)
        let importModel = SharedContentImportModel(store: store)
        let peerID = PeerID(str: "5152535455565758")
        baseModels.privateConversationModel.openConversation(for: peerID)
        _ = importModel.refresh(
            destination: .privateConversation(peerID: peerID, displayName: "lulu")
        )
        #expect(importModel.offer != nil)

        let models = AppEnvironmentModels(
            publicChatModel: baseModels.publicChatModel,
            privateInboxModel: baseModels.privateInboxModel,
            privateConversationModel: baseModels.privateConversationModel,
            verificationModel: baseModels.verificationModel,
            conversationUIModel: baseModels.conversationUIModel,
            composerAutocompleteModel: baseModels.composerAutocompleteModel,
            locationChannelsModel: baseModels.locationChannelsModel,
            peerListModel: baseModels.peerListModel,
            appChromeModel: baseModels.appChromeModel,
            boardAlertsModel: baseModels.boardAlertsModel,
            sharedContentImportModel: importModel
        )
        _ = mount(ContentView().installAppEnvironment(models))
        _ = mount(ContentPeopleSheetHarness().installAppEnvironment(models))
    }

    @Test
    func geohashAndTextMessageViews_renderCoreBranches() {
        let (viewModel, _, _) = makeSmokeViewModel()
        let featureModels = makeSmokeFeatureModels(for: viewModel)
        let geohashPeopleList = GeohashPeopleList(
            onTapPerson: {}
        )
        let filteredGeohashPeopleList = GeohashPeopleList(
            onTapPerson: {},
            searchQuery: "alice"
        )
        #expect(geohashPeopleList == GeohashPeopleList(onTapPerson: {}))
        #expect(geohashPeopleList != filteredGeohashPeopleList)
        let truncatableMessage = BitchatMessage(
            sender: viewModel.nickname,
            content: String(repeating: "verylongtoken ", count: 160),
            timestamp: Date(),
            isRelay: false,
            isPrivate: false,
            deliveryStatus: .sent
        )
        // Stamped with my peer ID, as every DM I send is, so the row takes
        // the own-DM delivery-status branch.
        let paymentMessage = BitchatMessage(
            sender: viewModel.nickname,
            content: "lightning:lnbc1test cashuA_test-token",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Bob",
            senderPeerID: viewModel.meshService.myPeerID,
            deliveryStatus: .partiallyDelivered(reached: 1, total: 2)
        )

        _ = mount(geohashPeopleList.environment(featureModels.peerListModel))
        _ = mount(geohashPeopleList.environment(featureModels.peerListModel))
        _ = mount(TextMessageView(message: truncatableMessage).environment(featureModels.conversationUIModel))
        _ = mount(TextMessageView(message: paymentMessage).environment(featureModels.conversationUIModel))

        #expect(truncatableMessage.content.count > TransportConfig.uiLongMessageLengthThreshold)
        #expect(paymentMessage.content.contains("lightning:") && paymentMessage.content.contains("cashu"))
    }

    @Test
    func voiceAndMediaViews_renderAndWarmCaches() async throws {
        let audioURL = try makeTemporaryAudioURL()
        // Use a dedicated cache instance and separate audio URL for the direct
        // probe: `WaveformCache.shared` is process-wide, so `VoiceNoteView`
        // warms `audioURL` concurrently and parallel suites calling
        // `panicClearAllData()` invoke `WaveformCache.shared.resetForPanic()`.
        let waveformCache = WaveformCache()
        let waveformProbeURL = try makeTemporaryAudioURL()
        let imageURL = try makeTemporaryImageURL()
        defer {
            try? FileManager.default.removeItem(at: audioURL)
            try? FileManager.default.removeItem(at: waveformProbeURL)
            try? FileManager.default.removeItem(at: imageURL)
            WaveformCache.shared.purge(url: audioURL)
            waveformCache.purge(url: waveformProbeURL)
        }

        let waveformView = WaveformView(
            samples: [0.1, 0.6, 0.3, 0.8],
            playbackProgress: 0.25,
            sendProgress: 0.75,
            onSeek: nil,
            isInteractive: false
        )
        let imageView = BlockRevealImageView(
            url: imageURL,
            revealProgress: 0.5,
            isSending: true,
            onCancel: {},
            initiallyBlurred: true,
            onOpen: {},
            onDelete: {}
        )
        let voiceNoteView = VoiceNoteView(
            url: audioURL,
            isSending: true,
            sendProgress: 0.4,
            onCancel: {}
        )
        let playback = VoiceNotePlaybackController(url: audioURL)

        _ = mount(waveformView)
        _ = mount(imageView)
        _ = mount(voiceNoteView)

        let bins = await withCheckedContinuation { continuation in
            waveformCache.waveform(for: waveformProbeURL, bins: 16) { values in
                continuation.resume(returning: values)
            }
        }
        playback.loadDuration()
        // loadDuration hops through a background queue and back to main; poll
        // instead of a fixed sleep so a loaded runner can't outlast the wait.
        _ = await TestHelpers.waitUntil({ playback.duration > 0 })
        playback.seek(to: 1.25)
        playback.stop()
        VoiceNotePlaybackCoordinator.shared.activate(playback)
        VoiceNotePlaybackCoordinator.shared.deactivate(playback)
        await VoiceRecorder.shared.cancelRecording(owner: VoiceRecorder.RecordingOwner())

        #expect(bins.count == 16)
        #expect(waveformCache.cachedWaveform(for: waveformProbeURL)?.count == 16)
        #expect(playback.duration > 0)
        #expect(playback.progress == 0)
    }

    @Test
    func messageRows_snapshotDeliveryStatusForSwiftUIDiffing() {
        // Regression: `BitchatMessage` is a reference type mutated in place
        // by `ConversationStore.applyDeliveryStatus`, and SwiftUI compares
        // reference-typed view fields by identity — so a status-only change
        // (delivered → read) on the SAME instance is invisible to the row's
        // structural diff and its body gets skipped even when the list
        // re-renders. The row views must therefore snapshot the status as a
        // value-typed stored property at init, so a rebuilt row value
        // compares different and re-renders.
        func deliveryStatusSnapshot(of row: Any) -> DeliveryStatus? {
            Mirror(reflecting: row).children
                .first { $0.label == "deliveryStatus" }?
                .value as? DeliveryStatus
        }

        let delivered = DeliveryStatus.delivered(to: "builder", at: Date(timeIntervalSince1970: 50))
        let message = BitchatMessage(
            id: "dm-status-1",
            sender: "anon",
            content: "hello",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "builder",
            senderPeerID: PeerID(str: "abcdef1234567890"),
            deliveryStatus: delivered
        )

        #expect(deliveryStatusSnapshot(of: TextMessageView(message: message)) == delivered)

        // In-place mutation of the shared instance (what the store does on a
        // READ ack); a freshly built row must carry the new status value.
        let read = DeliveryStatus.read(by: "builder", at: Date(timeIntervalSince1970: 100))
        message.deliveryStatus = read

        #expect(deliveryStatusSnapshot(of: TextMessageView(message: message)) == read)

        let mediaRow = MediaMessageView(
            message: message,
            media: .image(URL(fileURLWithPath: "/tmp/never-loaded.jpg"))
        )
        #expect(deliveryStatusSnapshot(of: mediaRow) == read)
    }

    @Test
    func cameraScannerView_previewAndCoordinatorSmoke() {
        #if os(iOS) || os(macOS)
        // Avoid constructing AVCaptureDeviceInput (and the TCC prompt it can
        // trigger) unless the host process already has camera authorization —
        // same class of isolation as keeping tests off the login keychain.
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        let preview = CameraScannerView.PreviewView(frame: .zero)
        let coordinator = CameraScannerCoordinator()

        #if os(iOS)
        _ = CameraScannerView.PreviewView.layerClass
        #elseif os(macOS)
        preview.layout()
        #endif
        _ = preview.videoPreviewLayer

        if status == .authorized {
            coordinator.setup(previewLayer: preview.videoPreviewLayer) { _ in }
            coordinator.setActive(false)
        }

        #expect(preview.videoPreviewLayer.videoGravity == .resizeAspectFill)
        #endif
    }

    #if os(iOS)
    @Test("Liquid Glass chat scroll view does not double-inset or offset the first message")
    func liquidGlassMessageList_doesNotDoubleTopInsetFirstMessage() async {
        let (viewModel, _, _) = makeSmokeViewModel()
        let featureModels = makeSmokeFeatureModels(for: viewModel)

        // Start in a populated #mesh channel (scrolled down) before switching
        // to an initially empty #ez channel where 2 Tor system messages arrive
        // with the keyboard up — reproducing channel switch, empty→populated
        // transition, and keyboard safe-area changes in one test.
        let meshHistory: [BitchatMessage] = (0..<80).map { i in
            BitchatMessage(
                id: "mesh-\(i)",
                sender: "alice",
                content: "crowded room message number \(i)",
                timestamp: Date(timeIntervalSince1970: 1_700_000_000 + Double(i)),
                isRelay: false
            )
        }
        viewModel.conversations.appendBatch(meshHistory, to: .mesh)

        let rootView = installSmokeEnvironment(
            ContentView(initialTab: .nearby).environment(\.appTheme, .liquidGlass),
            featureModels: featureModels
        )
        let host = UIHostingController(rootView: rootView)
        let windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window: UIWindow
        if let windowScene {
            window = UIWindow(windowScene: windowScene)
            window.frame = windowScene.coordinateSpace.bounds
        } else {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        }
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try? await Task.sleep(nanoseconds: 100_000_000)

        // Switch to empty #ez and simulate the keyboard opening.
        let channel = GeohashChannel(level: .region, geohash: "ez")
        featureModels.locationChannelsModel.select(.location(channel))
        viewModel.conversations.setActiveChannel(.location(channel))
        host.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 0, bottom: 330, right: 0)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        _ = await TestHelpers.waitUntil {
            featureModels.publicChatModel.activeChannel == .location(channel)
        }
        try? await Task.sleep(nanoseconds: 100_000_000)

        // Now deliver two system messages (matching the Tor restart screenshot).
        let first = BitchatMessage(
            id: "sys-1",
            sender: "system",
            content: "tor is restarting to restore connectivity...",
            timestamp: Date(timeIntervalSince1970: 1_700_001_000),
            isRelay: false
        )
        let second = BitchatMessage(
            id: "sys-2",
            sender: "system",
            content: "tor restarted. network routing restored.",
            timestamp: Date(timeIntervalSince1970: 1_700_001_001),
            isRelay: false
        )
        viewModel.conversations.append(first, to: .geohash("ez"))
        try? await Task.sleep(nanoseconds: 80_000_000)
        viewModel.conversations.append(second, to: .geohash("ez"))
        // Let followToBottom + 50ms retry settle.
        try? await Task.sleep(nanoseconds: 150_000_000)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        #expect(featureModels.publicChatModel.activeChannel == .location(channel))
        #expect(featureModels.publicChatModel.messages.count == 2)

        func findScrollView(in view: UIView) -> UIScrollView? {
            if let sv = view as? UIScrollView { return sv }
            for subview in view.subviews {
                if let found = findScrollView(in: subview) { return found }
            }
            return nil
        }

        func assertSingleTopInset(for hostController: UIHostingController<some View>, label: String) {
            let scrollView = findScrollView(in: hostController.view)
            #expect(scrollView != nil, "\(label): expected UIScrollView")
            guard let scrollView else { return }

            let frameTopInWindow = scrollView.superview?.convert(scrollView.frame.origin, to: window).y ?? scrollView.frame.origin.y
            let contentZeroInWindow = scrollView.convert(CGPoint.zero, to: window).y
            let hostSafeTop = hostController.view.safeAreaInsets.top
            let expectedMinTop = hostSafeTop + 40
            let expectedMaxTop = hostSafeTop + 80

            #expect(
                frameTopInWindow <= hostSafeTop + 1,
                "\(label): ScrollView frame should extend full-bleed behind the floating header (frameTop=\(frameTopInWindow), hostSafeTop=\(hostSafeTop))"
            )
            #expect(
                scrollView.safeAreaInsets.top <= hostSafeTop + 1,
                "\(label): ScrollView must not receive stacked safeAreaInsets from nested .safeAreaInset modifiers (scrollSafeTop=\(scrollView.safeAreaInsets.top), hostSafeTop=\(hostSafeTop))"
            )
            #expect(
                contentZeroInWindow >= expectedMinTop && contentZeroInWindow <= expectedMaxTop,
                "\(label): First message top (\(contentZeroInWindow)) outside single-header range [\(expectedMinTop), \(expectedMaxTop)] (adjustedContentInset=\(scrollView.adjustedContentInset), contentInset=\(scrollView.contentInset), contentOffset=\(scrollView.contentOffset), contentSize=\(scrollView.contentSize))"
            )
        }

        assertSingleTopInset(for: host, label: "#ez with 2 system messages + keyboard")

        // Also verify fresh launch -> banner dismissed -> empty #mesh -> 1 message + keyboard.
        let (meshViewModel, _, _) = makeSmokeViewModel()
        let meshFeatureModels = makeSmokeFeatureModels(for: meshViewModel)
        meshViewModel.bluetoothState = .poweredOff
        let meshHost = UIHostingController(rootView: installSmokeEnvironment(
            ContentView(initialTab: .nearby).environment(\.appTheme, .liquidGlass),
            featureModels: meshFeatureModels
        ))
        window.rootViewController = meshHost
        meshHost.view.frame = window.bounds
        meshHost.view.setNeedsLayout()
        meshHost.view.layoutIfNeeded()
        try? await Task.sleep(nanoseconds: 120_000_000)

        meshViewModel.bluetoothState = .poweredOn
        meshHost.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 0, bottom: 330, right: 0)
        meshViewModel.conversations.append(BitchatMessage(
            id: "yo-1",
            sender: "anon6990",
            content: "Yo",
            timestamp: Date(timeIntervalSince1970: 1_700_001_000),
            isRelay: false
        ), to: .mesh)
        try? await Task.sleep(nanoseconds: 150_000_000)
        meshHost.view.setNeedsLayout()
        meshHost.view.layoutIfNeeded()

        assertSingleTopInset(for: meshHost, label: "fresh #mesh after banner dismissal + 1 message + keyboard")
        window.isHidden = true
    }

    @Test("Liquid Glass short #mesh timeline stays anchored under header after voice note and chrome resize")
    func liquidGlassMessageList_shortTimelineAfterVoiceNoteAndChromeChanges() async {
        let (viewModel, _, _) = makeSmokeViewModel()
        let featureModels = makeSmokeFeatureModels(for: viewModel)

        // Reproduce a genuinely short #mesh timeline under Liquid Glass bubbles:
        // 1 system header + 3 archived echoes, then append a taller multi-line message.
        var archived: [BitchatMessage] = [
            BitchatMessage(
                id: "hdr-1",
                sender: "system",
                content: "Heard here earlier · last 6h",
                timestamp: Date(timeIntervalSince1970: 1_700_000_000),
                isRelay: false
            )
        ]
        for i in 0..<3 {
            archived.append(
                BitchatMessage(
                    id: "echo-\(i)",
                    sender: "anon6990",
                    content: "echo line \(i)",
                    timestamp: Date(timeIntervalSince1970: 1_700_000_001 + Double(i)),
                    isRelay: false
                )
            )
        }
        viewModel.conversations.appendBatch(archived, to: .mesh)

        let host = UIHostingController(rootView: installSmokeEnvironment(
            ContentView(initialTab: .nearby).environment(\.appTheme, .liquidGlass),
            featureModels: featureModels
        ))
        let windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = windowScene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        if let windowScene {
            window.frame = windowScene.coordinateSpace.bounds
        }
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try? await Task.sleep(nanoseconds: 150_000_000)

        func findScrollView(in view: UIView) -> UIScrollView? {
            if let sv = view as? UIScrollView { return sv }
            for subview in view.subviews {
                if let found = findScrollView(in: subview) { return found }
            }
            return nil
        }

        func assertPinnedUnderHeader(_ label: String, maxExtraTop: CGFloat = 80) {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            guard let sv = findScrollView(in: host.view) else {
                Issue.record("\(label): expected UIScrollView")
                return
            }
            let contentZeroY = sv.convert(CGPoint.zero, to: window).y
            let safeTop = host.view.safeAreaInsets.top
            let visibleHeight = sv.bounds.height - sv.adjustedContentInset.top - sv.adjustedContentInset.bottom
            if sv.contentSize.height <= visibleHeight + 1 {
                #expect(
                    contentZeroY >= safeTop + 40 && contentZeroY <= safeTop + maxExtraTop,
                    "\(label): First message drifted to \(contentZeroY) (safeTop=\(safeTop), offset=\(sv.contentOffset), adjInset=\(sv.adjustedContentInset), size=\(sv.contentSize))"
                )
            }
            #expect(
                sv.contentOffset.y >= -sv.adjustedContentInset.top - 0.5,
                "\(label): ScrollView overscrolled past top (offset=\(sv.contentOffset), adjInset=\(sv.adjustedContentInset))"
            )
        }

        assertPinnedUnderHeader("initial-7-archived")

        // 1. Trigger a top banner (BT off -> on) like startup/foreground transitions
        viewModel.bluetoothState = .poweredOff
        try? await Task.sleep(nanoseconds: 100_000_000)
        assertPinnedUnderHeader("bt-banner-shown", maxExtraTop: 120)

        viewModel.bluetoothState = .poweredOn
        try? await Task.sleep(nanoseconds: 100_000_000)
        assertPinnedUnderHeader("bt-banner-dismissed")

        // 2. Append a live message (removes showsAmbientFooter and triggers followToBottom)
        viewModel.conversations.append(
            BitchatMessage(
                id: "live-1",
                sender: "bob",
                content: "Line 1\nLine 2\nLine 3\nLine 4",
                timestamp: Date(timeIntervalSince1970: 1_700_000_100),
                isRelay: false
            ),
            to: .mesh
        )
        try? await Task.sleep(nanoseconds: 150_000_000)
        assertPinnedUnderHeader("after-live-append")

        // 3. Simulate keyboard up then down (regression: previously overscrolled contentOffset.y to -215.67)
        host.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 0, bottom: 330, right: 0)
        try? await Task.sleep(nanoseconds: 100_000_000)
        assertPinnedUnderHeader("keyboard-up")

        host.additionalSafeAreaInsets = .zero
        try? await Task.sleep(nanoseconds: 150_000_000)
        assertPinnedUnderHeader("keyboard-down")
        window.isHidden = true
    }
    #endif

    @Test("Message list external URL allowlist permits only safe schemes")
    func messageListExternalURLAllowlist() throws {
        let allowed = [
            "https://bitchat.free",
            "http://example.com",
            "HTTPS://EXAMPLE.COM/path",
            "cashu:cashuA_test",
            "lightning:lnbc1test",
            "bitchat://verify?name=alice"
        ]
        for raw in allowed {
            let url = try #require(URL(string: raw))
            #expect(MessageListExternalURLPolicy.isAllowed(url), "Expected \(raw) to be allowed")
        }

        let blocked = [
            "tel:+15551234567",
            "sms:+15551234567",
            "mailto:alice@example.com",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "itms-services://?action=download-manifest"
        ]
        for raw in blocked {
            let url = try #require(URL(string: raw))
            #expect(!MessageListExternalURLPolicy.isAllowed(url), "Expected \(raw) to be blocked")
        }
    }

    #if os(iOS)
    @Test("Duo book split layout mounts all 4 tabs cleanly in Glass and Matrix themes")
    func duoBookSplitAllTabsMount() {
        let (viewModel, _, _) = makeSmokeViewModel()
        let featureModels = makeSmokeFeatureModels(for: viewModel)
        let themes: [AppTheme] = [.liquidGlass, .matrix]
        let tabs: [AppRootTab] = [.chats, .nearby, .places, .settings]

        for theme in themes {
            for tab in tabs {
                let view = installSmokeEnvironment(
                    ContentView(initialTab: tab)
                        .environment(\.appTheme, theme)
                        .environment(\.horizontalSizeClass, .regular)
                        .frame(width: 951, height: 669),
                    featureModels: featureModels
                )
                let host = mount(view)
                _ = host
            }
        }
    }

    @Test("Duo vertical chrome rail mounts across all 4 tabs in Glass and Matrix themes")
    func duoVerticalChromeRailAllTabsMount() throws {
        let (viewModel, _, _) = makeSmokeViewModel()
        let featureModels = makeSmokeFeatureModels(for: viewModel)
        let railLayout = try #require(DuoVerticalRailLayout.resolve(
            preferredEdge: .trailing,
            safeArea: EdgeInsets(top: 0, leading: 0, bottom: 20, trailing: 84),
            containerWidth: 382
        ))
        let navItems: [SectionNavItem<AppRootTab>] = [
            SectionNavItem(tab: .chats, title: "Chats", systemImage: "bubble.left.and.bubble.right.fill", showsAlertDot: true),
            SectionNavItem(tab: .nearby, title: "Nearby", systemImage: "antenna.radiowaves.left.and.right"),
            SectionNavItem(tab: .places, title: "Places", systemImage: "globe.americas.fill"),
            SectionNavItem(tab: .settings, title: "Settings", systemImage: "gearshape.fill")
        ]
        let actions: [DuoRailActionItem] = [
            DuoRailActionItem(id: "people", systemImage: "antenna.radiowaves.left.and.right", accessibilityLabel: "People", countLabel: 7, action: {}),
            DuoRailActionItem(id: "walkie", systemImage: "radio", accessibilityLabel: "Walkie", isPulsing: true, action: {}),
            DuoRailActionItem(id: "search", systemImage: "magnifyingglass", accessibilityLabel: "Search", isSelected: true, action: {}),
            DuoRailActionItem(id: "notices", systemImage: "pin.fill", accessibilityLabel: "Notices", badgeCount: 2, action: {})
        ]

        let savedSettingsPane = UserDefaults.standard.string(forKey: AppInfoView.selectedPaneStorageKey)
        defer {
            if let savedSettingsPane {
                UserDefaults.standard.set(savedSettingsPane, forKey: AppInfoView.selectedPaneStorageKey)
            } else {
                UserDefaults.standard.removeObject(forKey: AppInfoView.selectedPaneStorageKey)
            }
        }

        let placeChannel = GeohashChannel(level: .city, geohash: "ez")

        for theme in [AppTheme.liquidGlass, .matrix] {
            let rail = DuoVerticalRail(
                layout: railLayout,
                currentTab: .nearby,
                navItems: navItems,
                actions: actions,
                onSelectTab: { _ in },
                onTripleTapPanic: {}
            )
            .environment(\.appTheme, theme)
            .frame(width: 84, height: 678)
            _ = mount(rail)

            for tab in [AppRootTab.chats, .nearby, .places, .settings] {
                let compact = installSmokeEnvironment(
                    ContentView(initialTab: tab)
                        .environment(\.appTheme, theme)
                        .environment(\.verticalRailLayoutOverride, railLayout)
                        .frame(width: 382, height: 658),
                    featureModels: featureModels
                )
                _ = mount(compact)
            }

            UserDefaults.standard.set(AppInfoView.Pane.settings.rawValue, forKey: AppInfoView.selectedPaneStorageKey)
            let settingsPane = installSmokeEnvironment(
                ContentView(initialTab: .settings)
                    .environment(\.appTheme, theme)
                    .environment(\.verticalRailLayoutOverride, railLayout)
                    .frame(width: 382, height: 658),
                featureModels: featureModels
            )
            _ = mount(settingsPane)
            UserDefaults.standard.set(AppInfoView.Pane.info.rawValue, forKey: AppInfoView.selectedPaneStorageKey)

            let placeRoom = installSmokeEnvironment(
                ContentView(initialTab: .places, initialPlaceChannel: placeChannel)
                    .environment(\.appTheme, theme)
                    .environment(\.verticalRailLayoutOverride, railLayout)
                    .frame(width: 382, height: 658),
                featureModels: featureModels
            )
            _ = mount(placeRoom)
        }

        func collectScrollViews(in view: UIView) -> [UIScrollView] {
            var result: [UIScrollView] = []
            if let scrollView = view as? UIScrollView {
                result.append(scrollView)
            }
            for subview in view.subviews {
                result.append(contentsOf: collectScrollViews(in: subview))
            }
            return result
        }

        // Verify synchronous rail mount + stacked Nearby CompactRailTitleHeader in Liquid Glass:
        // At 466x440 with 84pt trailing safe-area column (availableHeight = 242pt), Nearby's 4-item
        // actions capsule scrolls inside the trailing rail column (minX >= 382pt) on the first layout
        // pass, while the `#mesh` timeline stacks beneath CompactRailTitleHeader with zero top inset.
        let windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let duoBounds = CGRect(x: 0, y: 0, width: 466, height: 440)
        let window = windowScene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: duoBounds)
        window.frame = duoBounds

        let nearbyHost = UIHostingController(rootView: installSmokeEnvironment(
            ContentView(initialTab: .nearby)
                .environment(\.appTheme, .liquidGlass)
                .environment(\.verticalRailLayoutOverride, railLayout),
            featureModels: featureModels
        ))
        nearbyHost.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 0, bottom: 20, right: 84)
        window.rootViewController = nearbyHost
        window.makeKeyAndVisible()
        nearbyHost.view.frame = duoBounds
        nearbyHost.view.setNeedsLayout()
        nearbyHost.view.layoutIfNeeded()

        let nearbyScrollViews = collectScrollViews(in: nearbyHost.view)
        let railScrollView = nearbyScrollViews.first { sv in
            let originInHost = sv.superview?.convert(sv.frame.origin, to: nearbyHost.view) ?? .zero
            return originInHost.x >= 380
        }
        #expect(railScrollView != nil, "Expected ContentNavigationRail to mount synchronously in trailing 84pt column")

        let timelineScrollView = try #require(nearbyScrollViews.first { sv in
            let originInHost = sv.superview?.convert(sv.frame.origin, to: nearbyHost.view) ?? .zero
            return originInHost.x < 380
        })
        let timelineTopY = (timelineScrollView.superview?.convert(timelineScrollView.frame.origin, to: nearbyHost.view) ?? .zero).y
        #expect(
            timelineTopY >= 28,
            "Nearby vertical-rail Glass timeline must stack below CompactRailTitleHeader (timelineTopY=\(timelineTopY))"
        )
        #expect(
            timelineScrollView.adjustedContentInset.top <= 1,
            "Nearby vertical-rail Glass timeline must not apply floating top chrome inset (top=\(timelineScrollView.adjustedContentInset.top))"
        )

        // Active Place room keeps floating AppTopBar (back button + Chat|Feed picker) even with vertical rail.
        featureModels.locationChannelsModel.select(.location(placeChannel))
        let placeHost = UIHostingController(rootView: installSmokeEnvironment(
            ContentView(initialTab: .places, initialPlaceChannel: placeChannel)
                .environment(\.appTheme, .liquidGlass)
                .environment(\.verticalRailLayoutOverride, railLayout),
            featureModels: featureModels
        ))
        placeHost.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 0, bottom: 20, right: 84)
        window.rootViewController = placeHost
        placeHost.view.frame = duoBounds
        placeHost.view.setNeedsLayout()
        placeHost.view.layoutIfNeeded()

        let placeTimelineScrollView = try #require(collectScrollViews(in: placeHost.view).first { sv in
            let originInHost = sv.superview?.convert(sv.frame.origin, to: placeHost.view) ?? .zero
            return originInHost.x < 380
        })
        let placeTimelineTopY = (placeTimelineScrollView.superview?.convert(placeTimelineScrollView.frame.origin, to: placeHost.view) ?? .zero).y
        #expect(
            placeTimelineTopY <= 1,
            "Active Place room in Glass should remain full-bleed under floating AppTopBar (placeTimelineTopY=\(placeTimelineTopY))"
        )

        // Toggling vertical-rail mode on Nearby must preserve timeline UIScrollView identity
        // (and any mid-history scroll offset) across both Liquid Glass and Matrix layouts.
        featureModels.locationChannelsModel.select(.mesh)
        let historyBatch = (0..<35).map { idx in
            BitchatMessage(
                id: "rail-toggle-\(idx)",
                sender: "alice",
                content: "Mesh history line \(idx)\nSecond line \(idx)",
                timestamp: Date(timeIntervalSince1970: 1_700_010_000 + Double(idx)),
                isRelay: false
            )
        }
        viewModel.conversations.appendBatch(historyBatch, to: .mesh)

        struct NearbyRailToggleHarness: View {
            let railLayout: DuoVerticalRailLayout
            let theme: AppTheme
            let featureModels: SmokeFeatureModels
            var isRailEnabled: Bool

            var body: some View {
                installSmokeEnvironment(
                    ContentView(initialTab: .nearby)
                        .environment(\.appTheme, theme)
                        .environment(\.verticalRailLayoutOverride, isRailEnabled ? railLayout : nil),
                    featureModels: featureModels
                )
            }
        }

        for theme in [AppTheme.liquidGlass, .matrix] {
            let toggleHost = UIHostingController(
                rootView: NearbyRailToggleHarness(
                    railLayout: railLayout,
                    theme: theme,
                    featureModels: featureModels,
                    isRailEnabled: false
                )
            )
            window.rootViewController = toggleHost
            toggleHost.view.frame = duoBounds
            toggleHost.view.setNeedsLayout()
            toggleHost.view.layoutIfNeeded()

            let scrollViewBefore = try #require(collectScrollViews(in: toggleHost.view).first { sv in
                let originInHost = sv.superview?.convert(sv.frame.origin, to: toggleHost.view) ?? .zero
                return originInHost.x < 380
            })
            scrollViewBefore.setContentOffset(CGPoint(x: 0, y: 24), animated: false)
            toggleHost.view.layoutIfNeeded()

            toggleHost.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 0, bottom: 20, right: 84)
            toggleHost.rootView.isRailEnabled = true
            toggleHost.view.setNeedsLayout()
            toggleHost.view.layoutIfNeeded()

            let scrollViewDuringRail = try #require(collectScrollViews(in: toggleHost.view).first { sv in
                let originInHost = sv.superview?.convert(sv.frame.origin, to: toggleHost.view) ?? .zero
                return originInHost.x < 380
            })
            #expect(
                scrollViewDuringRail === scrollViewBefore,
                "Enabling vertical rail in \(theme) must not destroy and recreate the Nearby timeline ScrollView"
            )
            let maxBottomOffset = max(
                0,
                scrollViewDuringRail.contentSize.height - scrollViewDuringRail.bounds.height + scrollViewDuringRail.adjustedContentInset.bottom
            )
            if maxBottomOffset > 120 {
                #expect(
                    scrollViewDuringRail.contentOffset.y < maxBottomOffset - 60,
                    "Enabling vertical rail in \(theme) must not snap a mid-history reader to the bottom (offset=\(scrollViewDuringRail.contentOffset.y), maxBottom=\(maxBottomOffset))"
                )
            }

            toggleHost.additionalSafeAreaInsets = .zero
            toggleHost.rootView.isRailEnabled = false
            toggleHost.view.setNeedsLayout()
            toggleHost.view.layoutIfNeeded()

            let scrollViewAfter = try #require(collectScrollViews(in: toggleHost.view).first { sv in
                let originInHost = sv.superview?.convert(sv.frame.origin, to: toggleHost.view) ?? .zero
                return originInHost.x < 380
            })
            #expect(
                scrollViewAfter === scrollViewBefore,
                "Disabling vertical rail in \(theme) must not destroy and recreate the Nearby timeline ScrollView"
            )
        }

        window.isHidden = true
    }

    @Test("Duo Flex tabletop layout mounts Walkie-Talkie and Verification cleanly")
    func duoFlexTabletopViewsMount() {
        let (viewModel, _, _) = makeSmokeViewModel()
        let featureModels = makeSmokeFeatureModels(for: viewModel)
        let flex = ContentFlexLayout(topHeight: 455, gapHeight: 40, bottomHeight: 455)
        let voiceVM = VoiceRecordingViewModel()

        let walkie = installSmokeEnvironment(
            WalkieTalkieSheetView(voiceRecordingVM: voiceVM)
                .environment(\.contentFlexLayout, flex)
                .frame(width: 669, height: 950),
            featureModels: featureModels
        )
        _ = mount(walkie)

        let verify = VerificationSheetView(isPresented: .constant(true))
            .environment(featureModels.verificationModel)
            .environment(\.contentFlexLayout, flex)
            .frame(width: 669, height: 950)
        _ = mount(verify)
    }
    #endif

    @Test("ImagePreviewZoomPolicy clamps pan offsets, anchors double-tap zoom, and evaluates swipe-down dismiss")
    func imagePreviewZoomPolicy_geometryAndGestures() {
        let container = CGSize(width: 400, height: 800)
        let landscape = CGSize(width: 1600, height: 800) // fits to 400 x 200

        let fitted = ImagePreviewZoomPolicy.fittedImageSize(imageSize: landscape, in: container)
        #expect(fitted == CGSize(width: 400, height: 200))

        // At 1x zoom, pan is always clamped to zero.
        let unzoomed = ImagePreviewZoomPolicy.clampedOffset(
            CGSize(width: 120, height: -80),
            scale: 1.0,
            imageSize: landscape,
            containerSize: container
        )
        #expect(unzoomed == .zero)

        // At 2.5x zoom on 400x200 in 400x800: scaled is 1000x500 -> maxX = 300, maxY = 0.
        let clampedLandscape = ImagePreviewZoomPolicy.clampedOffset(
            CGSize(width: 500, height: 200),
            scale: 2.5,
            imageSize: landscape,
            containerSize: container
        )
        #expect(clampedLandscape == CGSize(width: 300, height: 0))

        // Double-tapping right of center shifts image left (negative x) and clamps within bounds.
        let rightTapOffset = ImagePreviewZoomPolicy.doubleTapZoomOffset(
            tapLocation: CGPoint(x: 350, y: 400),
            containerSize: container,
            targetScale: ImagePreviewZoomPolicy.doubleTapScale,
            imageSize: landscape
        )
        #expect(rightTapOffset.width < 0)
        #expect(rightTapOffset.width >= -300)
        #expect(rightTapOffset.height == 0)

        // Swipe-down dismiss requires downward predominantly-vertical motion past threshold.
        #expect(ImagePreviewZoomPolicy.shouldDismiss(
            translation: CGSize(width: 10, height: 120),
            predictedEndTranslation: CGSize(width: 10, height: 130)
        ))
        #expect(ImagePreviewZoomPolicy.shouldDismiss(
            translation: CGSize(width: 0, height: 45),
            predictedEndTranslation: CGSize(width: 0, height: 180)
        ))
        #expect(!ImagePreviewZoomPolicy.shouldDismiss(
            translation: CGSize(width: 140, height: 60),
            predictedEndTranslation: CGSize(width: 220, height: 80)
        ))
        #expect(!ImagePreviewZoomPolicy.shouldDismiss(
            translation: CGSize(width: 0, height: -150),
            predictedEndTranslation: CGSize(width: 0, height: -220)
        ))

        // Backdrop dims and image subtly shrinks during downward drag.
        #expect(ImagePreviewZoomPolicy.dismissBackdropOpacity(for: 0) == 1.0)
        #expect(ImagePreviewZoomPolicy.dismissBackdropOpacity(for: 150) < 1.0)
        #expect(ImagePreviewZoomPolicy.dismissBackdropOpacity(for: 600) == 0.25)
        #expect(ImagePreviewZoomPolicy.dismissScale(for: 0) == 1.0)
        #expect(ImagePreviewZoomPolicy.dismissScale(for: 300) < 1.0)
    }

    @Test("Image preview host and lightbox mount cleanly and route OpenImagePreviewAction")
    func imagePreviewHost_andActionSmoke() throws {
        var openedURL: URL?
        let sampleURL = try makeTemporaryImageURL()
        defer { try? FileManager.default.removeItem(at: sampleURL) }

        let action = OpenImagePreviewAction { openedURL = $0 }
        action(sampleURL)
        #expect(openedURL == sampleURL)

        #expect(
            ContentRootModalPresentationState(isImagePreviewPresented: true).hasPresentation
        )
        #expect(
            ContentPeopleSheetModalPresentationState(isImagePreviewPresented: true).hasPresentation
        )

        _ = mount(ImagePreviewView(url: sampleURL))
        _ = mount(Text("Hosted").imagePreviewHost(isPresented: .constant(false)))
    }

    @Test("ImagePreviewExportPolicy rejects missing, directory, and non-file URLs and guards document exporter")
    func imagePreviewExportPolicy_guardsMissingAndInvalidURLs() async throws {
        let sampleURL = try makeTemporaryImageURL()
        #expect(ImagePreviewExportPolicy.isExportableFile(at: sampleURL))

        let directoryURL = sampleURL.deletingLastPathComponent()
        #expect(!ImagePreviewExportPolicy.isExportableFile(at: directoryURL))

        let remoteURL = try #require(URL(string: "https://example.com/image.jpg"))
        #expect(!ImagePreviewExportPolicy.isExportableFile(at: remoteURL))

        #if os(iOS)
        var validTriggeredUnavailable = false
        let validController = ImagePreviewView.makeExporterViewController(
            for: sampleURL,
            onUnavailable: { validTriggeredUnavailable = true }
        )
        #expect(validController is UIDocumentPickerViewController)
        #expect(!validTriggeredUnavailable)
        #endif

        try FileManager.default.removeItem(at: sampleURL)
        #expect(!ImagePreviewExportPolicy.isExportableFile(at: sampleURL))

        #if os(iOS)
        var missingTriggeredUnavailable = false
        let fallbackController = ImagePreviewView.makeExporterViewController(
            for: sampleURL,
            onUnavailable: { missingTriggeredUnavailable = true }
        )
        #expect(!(fallbackController is UIDocumentPickerViewController))
        let notified = await TestHelpers.waitUntil { missingTriggeredUnavailable }
        #expect(notified)
        #endif
    }

    @Test("PrivateMessageListView advances timelineRevision across in-place delivery status transitions")
    func privateMessageListView_advancesRevisionOnStatusOnlyTransitions() {
        let (viewModel, _, _) = makeSmokeViewModel()
        let models = makeSmokeFeatureModels(for: viewModel)
        let peerID = PeerID(str: "0123456789abcdef")

        viewModel.conversations.setSelectedPrivatePeer(peerID)
        let message = BitchatMessage(
            id: "status-refresh-1",
            sender: viewModel.nickname,
            content: "hello",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "lulu",
            senderPeerID: viewModel.meshService.myPeerID,
            deliveryStatus: .sending
        )
        viewModel.conversations.append(message, to: .directPeer(peerID))

        struct Host: View {
            let peerID: PeerID
            let models: SmokeFeatureModels
            @State private var isAtBottom = true
            @State private var windowCount: [PeerID: Int] = [:]
            @State private var showSidebar = false
            @FocusState private var isTextFieldFocused: Bool

            var body: some View {
                PrivateMessageListView(
                    privatePeer: peerID,
                    isAtBottom: $isAtBottom,
                    windowCountPrivate: $windowCount,
                    showSidebar: $showSidebar,
                    isTextFieldFocused: $isTextFieldFocused
                )
                .installAppEnvironment(models.environmentModels)
            }
        }

        _ = mount(Host(peerID: peerID, models: models))

        let revAfterAppend = models.privateInboxModel.selectedTimelineRevision
        #expect(viewModel.conversations.setDeliveryStatus(.sent, forMessageID: message.id, in: .directPeer(peerID)))
        let revAfterSent = models.privateInboxModel.selectedTimelineRevision
        #expect(revAfterSent == revAfterAppend + 1)

        #expect(viewModel.conversations.setDeliveryStatus(.delivered(to: "lulu", at: Date()), forMessageID: message.id, in: .directPeer(peerID)))
        let revAfterDelivered = models.privateInboxModel.selectedTimelineRevision
        #expect(revAfterDelivered == revAfterSent + 1)

        #expect(viewModel.conversations.setDeliveryStatus(.read(by: "lulu", at: Date()), forMessageID: message.id, in: .directPeer(peerID)))
        let revAfterRead = models.privateInboxModel.selectedTimelineRevision
        #expect(revAfterRead == revAfterDelivered + 1)

        #expect(models.privateInboxModel.messages(for: peerID).count == 1)
        _ = mount(Host(peerID: peerID, models: models))
    }

    #if os(iOS)
    @Test("PrivateMessageListView lands at bottom for read history and stays at bottom after async history restore")
    func privateMessageListView_landsAtBottomAndSurvivesAsyncHistoryMerge() async {
        let (viewModel, _, _) = makeSmokeViewModel()
        let models = makeSmokeFeatureModels(for: viewModel)
        let peerID = PeerID(str: "0123456789abcdef")
        let convID = ConversationID.directPeer(peerID)

        // Start with 1 message (simulating cold-launch push handoff arriving before disk restore).
        viewModel.conversations.append(
            BitchatMessage(
                id: "handoff-newest",
                sender: "Alice",
                content: "Just arrived via push handoff",
                timestamp: Date(timeIntervalSince1970: 1_700_000_500),
                isRelay: false,
                isPrivate: true,
                senderPeerID: peerID
            ),
            to: convID
        )
        viewModel.conversations.setSelectedPrivatePeer(peerID)

        struct Host: View {
            let peerID: PeerID
            let models: SmokeFeatureModels
            @State private var isAtBottom = true
            @State private var windowCount: [PeerID: Int] = [:]
            @State private var showSidebar = false
            @FocusState private var isTextFieldFocused: Bool

            var body: some View {
                PrivateMessageListView(
                    privatePeer: peerID,
                    isAtBottom: $isAtBottom,
                    windowCountPrivate: $windowCount,
                    showSidebar: $showSidebar,
                    isTextFieldFocused: $isTextFieldFocused
                )
                .installAppEnvironment(models.environmentModels)
            }
        }

        let host = UIHostingController(rootView: Host(peerID: peerID, models: models).environment(\.appTheme, .liquidGlass))
        let windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = windowScene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        if let windowScene {
            window.frame = windowScene.coordinateSpace.bounds
        }
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try? await Task.sleep(nanoseconds: 120_000_000)

        // Now merge 80 older messages (simulating async encrypted history restore finishing).
        let older: [BitchatMessage] = (0..<80).map { idx in
            BitchatMessage(
                id: "hist-\(idx)",
                sender: idx.isMultiple(of: 2) ? "Alice" : viewModel.nickname,
                content: "Historical message number \(idx) with enough words to give realistic bubble height.",
                timestamp: Date(timeIntervalSince1970: 1_700_000_000 + Double(idx)),
                isRelay: false,
                isPrivate: true,
                senderPeerID: idx.isMultiple(of: 2) ? peerID : viewModel.meshService.myPeerID
            )
        }
        viewModel.conversations.mergeRestoredPrivateMessages(older, into: convID)
        viewModel.conversations.requestPrivateLanding()

        // Let multi-stage landing settle across layout passes.
        try? await Task.sleep(nanoseconds: 550_000_000)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        func findScrollView(in view: UIView) -> UIScrollView? {
            if let sv = view as? UIScrollView { return sv }
            for subview in view.subviews {
                if let found = findScrollView(in: subview) { return found }
            }
            return nil
        }

        guard let sv = findScrollView(in: host.view) else {
            Issue.record("Expected UIScrollView inside PrivateMessageListView")
            window.isHidden = true
            return
        }

        let minY = -sv.adjustedContentInset.top
        let maxY = max(minY, sv.contentSize.height - sv.bounds.height + sv.adjustedContentInset.bottom)
        #expect(maxY > minY + 100, "Expected 81 messages to overflow viewport (contentSize=\(sv.contentSize), bounds=\(sv.bounds))")
        #expect(
            maxY - sv.contentOffset.y <= 32,
            "Expected DM to land at bottom after async history restore (offsetY=\(sv.contentOffset.y), maxY=\(maxY), contentSize=\(sv.contentSize))"
        )
        window.isHidden = true
    }

    @Test("PrivateMessageListView lands on the unread section instead of top or bottom when a large unread backlog opens")
    func privateMessageListView_landsOnUnreadBacklog() async {
        let (viewModel, _, _) = makeSmokeViewModel()
        let models = makeSmokeFeatureModels(for: viewModel)
        let peerID = PeerID(str: "fedcba9876543210")
        let convID = ConversationID.directPeer(peerID)

        // 40 read messages + 45 unread messages -> unread boundary sits in the middle.
        let batch: [BitchatMessage] = (0..<85).map { idx in
            BitchatMessage(
                id: "u-\(idx)",
                sender: "Bob",
                content: "Message \(idx) in unread backlog scroll verification test.",
                timestamp: Date(timeIntervalSince1970: 1_700_000_000 + Double(idx)),
                isRelay: false,
                isPrivate: true,
                senderPeerID: peerID
            )
        }
        viewModel.conversations.appendBatch(batch, to: convID)
        viewModel.conversations.markUnread(convID, firstUnreadMessageID: "u-40")
        // Open conversation: snapshots "u-40" into activeSessionUnreadAnchor and clears unread badge.
        viewModel.conversations.setSelectedPrivatePeer(peerID)
        viewModel.conversations.markRead(convID)
        #expect(models.privateInboxModel.unreadAnchorMessageID(for: peerID) == "u-40")

        struct Host: View {
            let peerID: PeerID
            let models: SmokeFeatureModels
            @State private var isAtBottom = true
            @State private var windowCount: [PeerID: Int] = [:]
            @State private var showSidebar = false
            @FocusState private var isTextFieldFocused: Bool

            var body: some View {
                PrivateMessageListView(
                    privatePeer: peerID,
                    isAtBottom: $isAtBottom,
                    windowCountPrivate: $windowCount,
                    showSidebar: $showSidebar,
                    isTextFieldFocused: $isTextFieldFocused
                )
                .installAppEnvironment(models.environmentModels)
            }
        }

        let host = UIHostingController(rootView: Host(peerID: peerID, models: models).environment(\.appTheme, .liquidGlass))
        let windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = windowScene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        if let windowScene {
            window.frame = windowScene.coordinateSpace.bounds
        }
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try? await Task.sleep(nanoseconds: 550_000_000)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        func findScrollView(in view: UIView) -> UIScrollView? {
            if let sv = view as? UIScrollView { return sv }
            for subview in view.subviews {
                if let found = findScrollView(in: subview) { return found }
            }
            return nil
        }

        guard let sv = findScrollView(in: host.view) else {
            Issue.record("Expected UIScrollView inside PrivateMessageListView")
            window.isHidden = true
            return
        }

        let minY = -sv.adjustedContentInset.top
        let maxY = max(minY, sv.contentSize.height - sv.bounds.height + sv.adjustedContentInset.bottom)
        #expect(maxY > minY + 400, "Expected 85 messages to overflow viewport significantly")
        #expect(
            sv.contentOffset.y > minY + 100 && sv.contentOffset.y < maxY - 100,
            "Expected DM with 45 unread messages to land mid-timeline at first unread rather than top or bottom (offsetY=\(sv.contentOffset.y), minY=\(minY), maxY=\(maxY))"
        )
        window.isHidden = true
    }

    @Test("PrivateMessageListView still expands older history after user interrupts initial unread landing")
    func privateMessageListView_interruptedLandingStillAllowsHistoryExpansion() async {
        let (viewModel, _, _) = makeSmokeViewModel()
        let models = makeSmokeFeatureModels(for: viewModel)
        let peerID = PeerID(str: "0011223344556677")
        let convID = ConversationID.directPeer(peerID)

        // 80 read messages + 20 unread messages; start with a 40-message window
        // so `u-60` is the first rendered row and 60 earlier messages remain.
        let batch: [BitchatMessage] = (0..<100).map { idx in
            BitchatMessage(
                id: "u-\(idx)",
                sender: "Carol",
                content: "Message \(idx) in interrupted-landing history expansion test.",
                timestamp: Date(timeIntervalSince1970: 1_700_000_000 + Double(idx)),
                isRelay: false,
                isPrivate: true,
                senderPeerID: peerID
            )
        }
        viewModel.conversations.appendBatch(batch, to: convID)
        viewModel.conversations.markUnread(convID, firstUnreadMessageID: "u-80")
        viewModel.conversations.setSelectedPrivatePeer(peerID)
        viewModel.conversations.markRead(convID)

        @MainActor
        final class HostState: ObservableObject {
            @Published var isAtBottom = true
            @Published var windowCount: [PeerID: Int]
            @Published var showSidebar = false
            @Published var highlightedMessageID: String?
            @Published var jumpRequestID: Int = 0

            init(peerID: PeerID) {
                windowCount = [peerID: 40]
            }
        }

        struct Host: View {
            let peerID: PeerID
            let models: SmokeFeatureModels
            @ObservedObject var state: HostState
            @FocusState private var isTextFieldFocused: Bool

            var body: some View {
                PrivateMessageListView(
                    privatePeer: peerID,
                    isAtBottom: $state.isAtBottom,
                    windowCountPrivate: $state.windowCount,
                    showSidebar: $state.showSidebar,
                    isTextFieldFocused: $isTextFieldFocused,
                    highlightedMessageID: state.highlightedMessageID,
                    jumpRequestID: state.jumpRequestID
                )
                .installAppEnvironment(models.environmentModels)
            }
        }

        let state = HostState(peerID: peerID)
        let host = UIHostingController(rootView: Host(peerID: peerID, models: models, state: state).environment(\.appTheme, .liquidGlass))
        let windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = windowScene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        if let windowScene {
            window.frame = windowScene.coordinateSpace.bounds
        }
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        // Interrupt landing inside the initial 380 ms landing pass before it can
        // naturally settle `bottomSettledContextKey`.
        try? await Task.sleep(nanoseconds: 80_000_000)
        state.highlightedMessageID = "u-75"
        state.jumpRequestID += 1
        try? await Task.sleep(nanoseconds: 80_000_000)

        func findScrollView(in view: UIView) -> UIScrollView? {
            if let sv = view as? UIScrollView { return sv }
            for subview in view.subviews {
                if let found = findScrollView(in: subview) { return found }
            }
            return nil
        }

        guard let sv = findScrollView(in: host.view) else {
            Issue.record("Expected UIScrollView inside PrivateMessageListView")
            window.isHidden = true
            return
        }

        // Scroll to the top of the current 40-message window (`u-60`) without
        // ever visiting the bottom; expansion must still trigger.
        sv.setContentOffset(CGPoint(x: 0, y: -sv.adjustedContentInset.top), animated: false)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        let expanded = await TestHelpers.waitUntil(
            { (state.windowCount[peerID] ?? 40) > 40 },
            timeout: TestConstants.settleTimeout
        )
        #expect(
            expanded,
            "Expected windowCount to expand past 40 after interrupting landing and scrolling to top (windowCount=\(state.windowCount[peerID] ?? 40))"
        )
        window.isHidden = true
    }

    @Test("PrivateMessageListView scrolls to bottom when typing a reply or sending a reply from mid-timeline")
    func privateMessageListView_typingAndSendingReplyScrollsToBottom() async {
        let (viewModel, _, _) = makeSmokeViewModel()
        let models = makeSmokeFeatureModels(for: viewModel)
        let draftModel = ComposerDraftModel()
        let peerID = PeerID(str: "1122334455667788")
        let convID = ConversationID.directPeer(peerID)

        // 40 read messages + 45 unread messages -> initial landing sits mid-timeline at unread divider.
        let batch: [BitchatMessage] = (0..<85).map { idx in
            BitchatMessage(
                id: "r-\(idx)",
                sender: "Dana",
                content: "Message \(idx) in reply-typing scroll-to-bottom regression test.",
                timestamp: Date(timeIntervalSince1970: 1_700_000_000 + Double(idx)),
                isRelay: false,
                isPrivate: true,
                senderPeerID: peerID
            )
        }
        viewModel.conversations.appendBatch(batch, to: convID)
        viewModel.conversations.markUnread(convID, firstUnreadMessageID: "r-40")
        viewModel.conversations.setSelectedPrivatePeer(peerID)
        viewModel.conversations.markRead(convID)

        struct Host: View {
            let peerID: PeerID
            let models: SmokeFeatureModels
            let draftModel: ComposerDraftModel
            @State private var isAtBottom = true
            @State private var windowCount: [PeerID: Int] = [:]
            @State private var showSidebar = false
            @FocusState private var isTextFieldFocused: Bool

            var body: some View {
                PrivateMessageListView(
                    privatePeer: peerID,
                    isAtBottom: $isAtBottom,
                    windowCountPrivate: $windowCount,
                    showSidebar: $showSidebar,
                    isTextFieldFocused: $isTextFieldFocused
                )
                .installAppEnvironment(models.environmentModels)
                .environment(\.composerDraftModel, draftModel)
            }
        }

        let host = UIHostingController(
            rootView: Host(peerID: peerID, models: models, draftModel: draftModel).environment(\.appTheme, .liquidGlass)
        )
        let windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = windowScene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        if let windowScene {
            window.frame = windowScene.coordinateSpace.bounds
        }
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try? await Task.sleep(nanoseconds: 550_000_000)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        func findScrollView(in view: UIView) -> UIScrollView? {
            if let sv = view as? UIScrollView { return sv }
            for subview in view.subviews {
                if let found = findScrollView(in: subview) { return found }
            }
            return nil
        }

        guard let sv = findScrollView(in: host.view) else {
            Issue.record("Expected UIScrollView inside PrivateMessageListView")
            window.isHidden = true
            return
        }

        let minYBefore = -sv.adjustedContentInset.top
        let maxYBefore = max(minYBefore, sv.contentSize.height - sv.bounds.height + sv.adjustedContentInset.bottom)
        #expect(sv.contentOffset.y < maxYBefore - 100, "Expected initial unread landing to sit above bottom")

        // A scroll animation can still be in flight after a fixed delay.
        // Require the same tolerance through subsequent layout passes.
        func expectSettledAtBottom(after action: String) async {
            var arrived: ContinuousClock.Instant?
            var bottom = maxYBefore
            let settled = await TestHelpers.waitUntil {
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                bottom = max(-sv.adjustedContentInset.top, sv.contentSize.height - sv.bounds.height + sv.adjustedContentInset.bottom)
                guard abs(bottom - sv.contentOffset.y) <= 32 else {
                    arrived = nil
                    return false
                }
                guard let start = arrived else {
                    arrived = .now
                    return false
                }
                return start.duration(to: .now) >= .milliseconds(100)
            }
            #expect(settled, "Expected bottom after \(action) (offsetY=\(sv.contentOffset.y), maxY=\(bottom))")
        }

        // 1. Typing a reply in the composer scrolls the list to the bottom.
        draftModel.setReplyTarget(MessageReplyTarget(messageID: "r-84", sender: "Dana", content: "Message 84"))
        draftModel.replaceText("On my way!")
        await expectSettledAtBottom(after: "typing a reply")

        // 2. Scroll back to top and send our own reply -> must settle cleanly at the bottom.
        sv.setContentOffset(CGPoint(x: 0, y: -sv.adjustedContentInset.top), animated: false)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try? await Task.sleep(nanoseconds: 80_000_000)

        let replyText = draftModel.takeMessageToSend() ?? "On my way!"
        viewModel.conversations.append(
            BitchatMessage(
                id: "own-reply-1",
                sender: viewModel.nickname,
                content: replyText,
                timestamp: Date(timeIntervalSince1970: 1_700_000_200),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "Dana",
                senderPeerID: viewModel.meshService.myPeerID,
                deliveryStatus: .sending
            ),
            to: convID
        )
        await expectSettledAtBottom(after: "sending a reply")
        window.isHidden = true
    }
    #endif
}
