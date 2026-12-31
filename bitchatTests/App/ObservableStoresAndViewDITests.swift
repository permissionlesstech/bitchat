//
// ObservableStoresAndViewDITests.swift
// bitchatTests
//
// Regression tests for `@Observable` migration of `PeerIdentityStore` and
// `LocationPresenceStore`, direct SwiftUI/Observation propagation into feature
// models, and isolated view dependency injection without `.shared` singletons.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import Foundation
import Observation
import SwiftUI
import Testing
#if os(iOS)
import UIKit
#else
import AppKit
#endif
@testable import bitchat

@Suite("Observable Stores & View DI", .serialized)
@MainActor
struct ObservableStoresAndViewDITests {

    // MARK: - Helpers

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "ObservableStoresAndViewDITests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeLocationManager() -> LocationStateManager {
        LocationStateManager(storage: makeIsolatedDefaults())
    }

    private func makeViewModel(
        transport: MockTransport = MockTransport(),
        peerIdentityStore: PeerIdentityStore = PeerIdentityStore(),
        locationPresenceStore: LocationPresenceStore = LocationPresenceStore(),
        locationManager: LocationStateManager? = nil,
        identityManager: SecureIdentityStateManagerProtocol? = nil
    ) -> ChatViewModel {
        let keychain = MockKeychain()
        let defaults = makeIsolatedDefaults()
        return ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: identityManager ?? MockIdentityManager(keychain),
            transport: transport,
            peerIdentityStore: peerIdentityStore,
            locationPresenceStore: locationPresenceStore,
            locationManager: locationManager ?? makeLocationManager(),
            favoritesService: FavoritesPersistenceService(keychain: keychain),
            userDefaults: defaults,
            panicMediaWipe: {}
        )
    }

    private func makeIsolatedViewServices(
        tempDir: URL
    ) -> AppViewServices {
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        let bridge = BridgeService(defaults: defaults)
        let wallet = CashuWalletStore.makeForTesting(
            keychain: MockKeychain(),
            fileStore: AppSupportFileStore(
                fileURL: tempDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            )
        )
        let radarStore = CrewRadarStore()
        let coordinator = TriBandRadioCoordinator(
            uwbService: UWBRangingService(userDefaults: defaults),
            wifiBulkService: WiFiBulkTransferService(userDefaults: defaults),
            loraBridgeService: LoRaBridgeService(userDefaults: defaults),
            crewRadarStore: radarStore
        )
        let locationManager = LocationStateManager(storage: defaults)
        #if os(iOS)
        let pushWakeup = PushWakeupService(
            keychain: MockKeychain(),
            defaults: defaults
        )
        let systemPTT = SystemPTTChannelManager(isRuntimeAvailable: { false })
        return AppViewServices(
            bridgeService: bridge,
            cashuWalletStore: wallet,
            triBandRadioCoordinator: coordinator,
            crewRadarStore: radarStore,
            locationStateManager: locationManager,
            pushWakeupService: pushWakeup,
            systemPTTChannelManager: systemPTT
        )
        #else
        return AppViewServices(
            bridgeService: bridge,
            cashuWalletStore: wallet,
            triBandRadioCoordinator: coordinator,
            crewRadarStore: radarStore,
            locationStateManager: locationManager
        )
        #endif
    }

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

    private func drainMainQueue() async {
        for _ in 0..<4 {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    // MARK: - PeerIdentityStore @Observable Tracking

    @Test("PeerIdentityStore isolates encryption status and verification observation tracking")
    func peerIdentityStorePerPropertyObservationIsolation() {
        let store = PeerIdentityStore()
        let peerID = PeerID(str: "0011223344556677")

        let encryptionInvalidations = ObservationCounter()
        let verificationInvalidations = ObservationCounter()
        withObservationTracking {
            _ = store.encryptionStatuses
        } onChange: {
            encryptionInvalidations.increment()
        }
        withObservationTracking {
            _ = store.verifiedFingerprints
            _ = store.verifiedFingerprintsRevision
        } onChange: {
            verificationInvalidations.increment()
        }

        // Mutating non-observed caches and mappings never triggers any invalidation.
        store.setFingerprint("fp-1", for: peerID)
        store.setStablePeerID(PeerID(str: "stable-1"), forShortID: peerID)
        store.setSelectedPrivateChatFingerprint("fp-1")
        store.setCachedEncryptionStatus(.noiseHandshaking, for: peerID)
        #expect(encryptionInvalidations.value == 0)
        #expect(verificationInvalidations.value == 0)

        // Updating encryption status invalidates only encryption observers.
        store.setEncryptionStatus(.noiseSecured, for: peerID)
        #expect(encryptionInvalidations.value == 1)
        #expect(verificationInvalidations.value == 0)

        // Re-arm encryption tracking and verify that fingerprint verification
        // invalidates only verification observers.
        withObservationTracking {
            _ = store.encryptionStatuses
        } onChange: {
            encryptionInvalidations.increment()
        }
        store.setVerified("fp-1", verified: true)
        #expect(verificationInvalidations.value == 1)
        #expect(encryptionInvalidations.value == 1)
        #expect(store.verifiedFingerprintsRevision == 1)
    }

    // MARK: - LocationPresenceStore @Observable Tracking

    @Test("LocationPresenceStore isolates nickname, teleport, and geohash observation tracking")
    func locationPresenceStorePerPropertyObservationIsolation() {
        let store = LocationPresenceStore()
        store.setCurrentGeohash("u4pruy")

        let nicknameInvalidations = ObservationCounter()
        let teleportInvalidations = ObservationCounter()
        let geohashInvalidations = ObservationCounter()

        withObservationTracking {
            _ = store.geoNicknames
        } onChange: {
            nicknameInvalidations.increment()
        }
        withObservationTracking {
            _ = store.teleportedGeo
        } onChange: {
            teleportInvalidations.increment()
        }
        withObservationTracking {
            _ = store.currentGeohash
        } onChange: {
            geohashInvalidations.increment()
        }

        // Marking a teleported pubkey invalidates only teleport observers.
        store.markTeleported("AABBCC")
        #expect(teleportInvalidations.value == 1)
        #expect(nicknameInvalidations.value == 0)
        #expect(geohashInvalidations.value == 0)

        // Setting a nickname invalidates only nickname observers.
        store.setNickname("alice", for: "AABBCC")
        #expect(nicknameInvalidations.value == 1)
        #expect(geohashInvalidations.value == 0)

        // Repeating the identical nickname is a no-op and does not invalidate.
        withObservationTracking {
            _ = store.geoNicknames
        } onChange: {
            nicknameInvalidations.increment()
        }
        #expect(store.setNickname("alice", for: "aabbcc") == false)
        #expect(nicknameInvalidations.value == 1)

        // Switching geohash invalidates currentGeohash and clears presence state.
        store.setCurrentGeohash("9q8yy")
        #expect(geohashInvalidations.value == 1)
        #expect(store.geoNicknames.isEmpty)
        #expect(store.teleportedGeo.isEmpty)
    }

    // MARK: - Direct @Observable Propagation into Feature Models

    @Test("ConversationUIModel and VerificationModel track PeerIdentityStore synchronously without Combine lag")
    func conversationUIAndVerificationTrackPeerIdentityStoreDirectly() {
        let transport = MockTransport()
        let peerIdentityStore = PeerIdentityStore()
        let viewModel = makeViewModel(
            transport: transport,
            peerIdentityStore: peerIdentityStore
        )
        let peerID = PeerID(str: "0011223344556677")
        let fingerprint = "direct-obs-fingerprint"
        transport.peerFingerprints[peerID] = fingerprint

        let locationChannelsModel = LocationChannelsModel(manager: viewModel.locationManager)
        let privateConversationModel = PrivateConversationModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: locationChannelsModel,
            peerIdentityStore: peerIdentityStore
        )
        let uiModel = ConversationUIModel(
            chatViewModel: viewModel,
            privateConversationModel: privateConversationModel,
            conversations: viewModel.conversations
        )
        let verificationModel = VerificationModel(
            chatViewModel: viewModel,
            privateConversationModel: privateConversationModel,
            peerIdentityStore: peerIdentityStore
        )

        let uiInvalidations = ObservationCounter()
        let verifyInvalidations = ObservationCounter()
        let encryptionInvalidations = ObservationCounter()

        withObservationTracking {
            _ = uiModel.verifiedRenderRevision
        } onChange: {
            uiInvalidations.increment()
        }
        withObservationTracking {
            _ = verificationModel.isVerified(peerID: peerID)
        } onChange: {
            verifyInvalidations.increment()
        }
        withObservationTracking {
            _ = verificationModel.fingerprintPresentation(for: peerID)
        } onChange: {
            encryptionInvalidations.increment()
        }

        // Synchronous invalidation: no DispatchQueue.main hop required.
        peerIdentityStore.setVerified(fingerprint, verified: true)
        #expect(uiInvalidations.value == 1)
        #expect(verifyInvalidations.value == 1)
        #expect(encryptionInvalidations.value == 1)
        #expect(verificationModel.isVerified(peerID: peerID))

        // Re-arm fingerprint presentation tracking and mutate encryption status.
        withObservationTracking {
            _ = verificationModel.fingerprintPresentation(for: peerID)
        } onChange: {
            encryptionInvalidations.increment()
        }
        peerIdentityStore.setEncryptionStatus(.noiseVerified, for: peerID)
        #expect(encryptionInvalidations.value == 2)
    }

    @Test("PeerListModel and PrivateConversationModel react to @Observable store updates without Combine subscriptions")
    func peerListAndPrivateConversationReactToObservableStores() async {
        let transport = MockTransport()
        let peerIdentityStore = PeerIdentityStore()
        let locationPresenceStore = LocationPresenceStore()
        let viewModel = makeViewModel(
            transport: transport,
            peerIdentityStore: peerIdentityStore,
            locationPresenceStore: locationPresenceStore
        )
        let noiseKey = withUnsafeBytes(of: (UUID().uuid, UUID().uuid)) { Data($0) }
        let relayNoiseKey = withUnsafeBytes(of: (UUID().uuid, UUID().uuid)) { Data($0) }
        let peerID = PeerID(publicKey: noiseKey)
        let relayPeerID = PeerID(publicKey: relayNoiseKey)
        let fingerprint = noiseKey.sha256Fingerprint()
        transport.peerFingerprints[peerID] = fingerprint
        transport.peerNicknames[peerID] = "alice"
        transport.connectedPeers.insert(relayPeerID)
        transport.reachablePeers.insert(peerID)
        transport.updatePeerSnapshots([
            TransportPeerSnapshot(
                peerID: relayPeerID,
                nickname: "relay",
                isConnected: true,
                noisePublicKey: relayNoiseKey,
                lastSeen: Date()
            ),
            TransportPeerSnapshot(
                peerID: peerID,
                nickname: "alice",
                isConnected: false,
                noisePublicKey: noiseKey,
                lastSeen: Date()
            )
        ])

        let locationChannelsModel = LocationChannelsModel(manager: viewModel.locationManager)
        let privateConversationModel = PrivateConversationModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: locationChannelsModel,
            peerIdentityStore: peerIdentityStore
        )
        let peerListModel = PeerListModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: locationChannelsModel,
            peerIdentityStore: peerIdentityStore,
            locationPresenceStore: locationPresenceStore,
            favoritesProvider: { [:] }
        )

        privateConversationModel.openConversation(for: peerID)
        let peerListed = await TestHelpers.waitUntil({
            peerListModel.meshRows.contains { $0.peerID == peerID }
        }, timeout: TestConstants.settleTimeout)
        #expect(peerListed)

        #expect(peerListModel.meshRows.first(where: { $0.peerID == peerID })?.showsVerifiedBadgeWhenOffline == false)
        #expect(privateConversationModel.selectedHeaderState?.isVerified == false)

        peerIdentityStore.setVerified(fingerprint, verified: true)
        await drainMainQueue()

        #expect(peerListModel.meshRows.first(where: { $0.peerID == peerID })?.showsVerifiedBadgeWhenOffline == true)
        #expect(privateConversationModel.selectedHeaderState?.isVerified == true)

        // LocationPresenceStore teleport update refreshes geohash rows without
        // disturbing unrelated mesh rows.
        let meshInvalidations = ObservationCounter()
        withObservationTracking {
            _ = peerListModel.meshRows
        } onChange: {
            meshInvalidations.increment()
        }
        locationPresenceStore.setCurrentGeohash("9q8yy")
        locationPresenceStore.markTeleported(String(repeating: "a", count: 64))
        await drainMainQueue()
        #expect(meshInvalidations.value == 0)
    }

    // MARK: - Isolated View Dependency Injection

    @Test("AppRuntime forwards its injected LocationStateManager into AppEnvironmentModels.viewServices")
    func appRuntimeWiresInjectedLocationManagerIntoViewServices() {
        let isolatedLocationManager = makeLocationManager()
        var deps = AppRuntimeDependencies.live()
        deps.locationManager = { isolatedLocationManager }

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            sharedContentStore: nil,
            dependencies: deps,
            transport: MockTransport(),
            userDefaults: makeIsolatedDefaults()
        )

        #expect(runtime.environmentModels.viewServices.locationStateManager === isolatedLocationManager)
        #expect(runtime.environmentModels.viewServices.locationStateManager !== LocationStateManager.shared)
    }

    @Test("Refactored primary views and sheets render with isolated injected services without touching .shared")
    func refactoredSheetsRenderWithIsolatedServices() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("observable-view-di-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let services = makeIsolatedViewServices(tempDir: tempDir)
        let viewModel = makeViewModel(locationManager: services.locationStateManager)
        let locationChannelsModel = LocationChannelsModel(manager: services.locationStateManager)
        let privateInboxModel = PrivateInboxModel(conversations: viewModel.conversations)
        let privateConversationModel = PrivateConversationModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: locationChannelsModel
        )
        let verificationModel = VerificationModel(
            chatViewModel: viewModel,
            privateConversationModel: privateConversationModel
        )
        let conversationUIModel = ConversationUIModel(
            chatViewModel: viewModel,
            privateConversationModel: privateConversationModel,
            conversations: viewModel.conversations
        )
        let peerListModel = PeerListModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: locationChannelsModel
        )
        let environmentModels = AppEnvironmentModels(
            publicChatModel: PublicChatModel(conversations: viewModel.conversations),
            privateInboxModel: privateInboxModel,
            privateConversationModel: privateConversationModel,
            verificationModel: verificationModel,
            conversationUIModel: conversationUIModel,
            composerAutocompleteModel: ComposerAutocompleteModel(chatViewModel: viewModel),
            locationChannelsModel: locationChannelsModel,
            peerListModel: peerListModel,
            appChromeModel: AppChromeModel(chatViewModel: viewModel, privateInboxModel: privateInboxModel),
            boardAlertsModel: BoardAlertsModel(
                arrivals: Empty(completeImmediately: false).eraseToAnyPublisher(),
                dependencies: BoardAlertsModel.Dependencies(
                    isOwnPost: { _ in false },
                    emitSystemLine: { _, _ in }
                )
            ),
            sharedContentImportModel: SharedContentImportModel(store: nil),
            viewServices: services
        )

        // Mutate isolated services and confirm global singletons stay untouched.
        services.bridgeService.setEnabled(true)
        #expect(services.bridgeService !== BridgeService.shared)
        #expect(services.cashuWalletStore !== CashuWalletStore.shared)
        #expect(services.triBandRadioCoordinator !== TriBandRadioCoordinator.shared)
        #expect(services.crewRadarStore !== CrewRadarStore.shared)
        #expect(services.locationStateManager !== LocationStateManager.shared)

        let group = BitchatGroup(
            groupID: Data(repeating: 0x55, count: 16),
            name: "trail-crew",
            epoch: 1,
            members: [
                GroupMember(
                    fingerprint: String(repeating: "aa", count: 32),
                    signingKey: Data(repeating: 0x01, count: 32),
                    nickname: "alice"
                )
            ],
            creatorFingerprint: String(repeating: "aa", count: 32)
        )
        services.crewRadarStore.setLocationSharing(true, for: group.groupID)
        #expect(!CrewRadarStore.shared.isSharingLocation(for: group.groupID))

        let voiceVM = VoiceRecordingViewModel()
        _ = mount(
            AppInfoView(services: services)
                .installAppEnvironment(environmentModels)
        )
        _ = mount(TriBandRadioSheetView(coordinator: services.triBandRadioCoordinator))
        _ = mount(CashuWalletSheetView(wallet: services.cashuWalletStore))
        _ = mount(
            CrewRadarSheetView(
                group: group,
                crewInviteURL: URL(string: "https://bitchat.free/crew/test"),
                radarStore: services.crewRadarStore,
                locationManager: services.locationStateManager,
                triBandRadio: services.triBandRadioCoordinator,
                onSendLocationBeacon: { _ in },
                onSendCheckIn: { _, _ in },
                onOpenWalkieTalkie: {}
            )
        )
        _ = mount(
            WalkieTalkieSheetView(
                voiceRecordingVM: voiceVM,
                services: services
            )
            .installAppEnvironment(environmentModels)
        )
    }

    @Test("Refactored primary view files contain no direct @ObservedObject .shared singleton bindings")
    func refactoredViewsDoNotBindSharedSingletonsDirectly() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // App
            .deletingLastPathComponent() // bitchatTests
            .deletingLastPathComponent() // repo root

        let viewFiles = [
            "bitchat/Views/AppInfoView.swift",
            "bitchat/Views/TriBandRadioSheetView.swift",
            "bitchat/Views/CashuWalletSheetView.swift",
            "bitchat/Views/CrewRadarSheetView.swift",
            "bitchat/Views/WalkieTalkieSheetView.swift"
        ]

        let pattern = try NSRegularExpression(pattern: #"@ObservedObject[^\n]*\.shared\b"#)
        for relativePath in viewFiles {
            let source = try String(
                contentsOf: repoRoot.appendingPathComponent(relativePath),
                encoding: .utf8
            )
            let range = NSRange(source.startIndex..., in: source)
            let match = pattern.firstMatch(in: source, range: range)
            #expect(match == nil, "\(relativePath) must not bind @ObservedObject singletons directly")
        }
    }

    @Test("App target uses @Observable with zero ObservableObject, @Published, or Combine view wrappers")
    func appTargetHasZeroObservableObjectConformancesOrLegacyViewWrappers() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // App
            .deletingLastPathComponent() // bitchatTests
            .deletingLastPathComponent() // repo root
        let appRoot = repoRoot.appendingPathComponent("bitchat")
        let viewsRoot = appRoot.appendingPathComponent("Views")

        let observableObjectPattern = try NSRegularExpression(pattern: #"\bObservableObject\b"#)
        let publishedPattern = try NSRegularExpression(pattern: #"(?m)^\s*(?:private\s+|fileprivate\s+|internal\s+|public\s+)?@Published\b"#)
        let legacyWrapperPattern = try NSRegularExpression(pattern: #"@(?:ObservedObject|StateObject|EnvironmentObject)\b"#)
        let inlinePeerStatusPattern = try NSRegularExpression(pattern: #"Notification\.Name\("peerStatusUpdated"\)"#)

        let enumerator = try #require(FileManager.default.enumerator(at: appRoot, includingPropertiesForKeys: nil))
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            let range = NSRange(source.startIndex..., in: source)
            let relativePath = fileURL.path.replacingOccurrences(of: repoRoot.path + "/", with: "")
            #expect(
                observableObjectPattern.firstMatch(in: source, range: range) == nil,
                "\(relativePath) must use @Observable instead of ObservableObject"
            )
            #expect(
                publishedPattern.firstMatch(in: source, range: range) == nil,
                "\(relativePath) must not declare @Published properties"
            )
            if relativePath != "bitchat/Services/FavoritesPersistenceService.swift" {
                #expect(
                    inlinePeerStatusPattern.firstMatch(in: source, range: range) == nil,
                    "\(relativePath) must use typed .peerStatusUpdated instead of raw Notification.Name string"
                )
            }
            if fileURL.path.hasPrefix(viewsRoot.path + "/") {
                #expect(
                    legacyWrapperPattern.firstMatch(in: source, range: range) == nil,
                    "\(relativePath) must not use @ObservedObject, @StateObject, or @EnvironmentObject"
                )
            }
        }
    }

    @Test("LocalWebOfTrustService invalidates @Observable readers on block/unblock and notification")
    func localWebOfTrustServiceObservableBlockedPubkeysTracking() async {
        let keychain = MockKeychain()
        let identityManager = MockIdentityManager(keychain)
        let center = NotificationCenter()
        let service = LocalWebOfTrustService(
            identityManager: identityManager,
            notificationCenter: center
        )
        let pubkey = String(repeating: "a", count: 64)

        let invalidations = ObservationCounter()
        withObservationTracking {
            _ = service.blockedNostrPubkeys()
        } onChange: {
            invalidations.increment()
        }

        service.blockNostrAuthor(pubkey)
        #expect(invalidations.value == 1)
        #expect(service.blockedNostrPubkeys().contains(pubkey))

        withObservationTracking {
            _ = service.blockedNostrPubkeys()
        } onChange: {
            invalidations.increment()
        }
        center.post(name: SecureIdentityStateManager.blockedUsersDidChangeNotification, object: nil)
        #expect(await TestHelpers.waitUntil { invalidations.value == 2 })

        service.unblockNostrAuthor(pubkey)
        #expect(!service.blockedNostrPubkeys().contains(pubkey))
    }

    @Test("LocalWebOfTrustService invalidates trust readers when a contact vouches for an author")
    func localWebOfTrustServiceRefreshesAfterVouch() async {
        final class VoucherCount { var value = 0 }
        let vouchers = VoucherCount()
        let center = NotificationCenter()
        let pubkey = String(repeating: "b", count: 64)
        let service = LocalWebOfTrustService(
            notificationCenter: center,
            noiseKeyLookup: { $0 == pubkey ? Data(repeating: 0xBB, count: 32) : nil },
            validVoucherCount: { _ in vouchers.value }
        )

        let invalidations = ObservationCounter()
        withObservationTracking {
            #expect(!service.isTrustedAuthor(pubkey))
        } onChange: {
            invalidations.increment()
        }

        vouchers.value = 1
        center.post(name: .peerStatusUpdated, object: nil)

        #expect(await TestHelpers.waitUntil { invalidations.value == 1 })
        #expect(service.trust(forNostrPubkey: pubkey) == .vouched(voucherCount: 1))
    }

    @Test("Verifying and unverifying a contact invalidates trust readers", arguments: [true, false])
    func trustReadersRefreshAfterVerificationChange(verify: Bool) async {
        let noiseKey = Data(repeating: 0xCC, count: 32)
        let peerID = PeerID(publicKey: noiseKey)
        let transport = MockTransport()
        transport.peerFingerprints[peerID] = noiseKey.sha256Fingerprint()
        let identityManager = SecureIdentityStateManager(MockKeychain())
        let viewModel = makeViewModel(transport: transport, identityManager: identityManager)
        let pubkey = String(repeating: "c", count: 64)
        let service = LocalWebOfTrustService(
            identityManager: identityManager,
            noiseKeyLookup: { $0 == pubkey ? noiseKey : nil }
        )
        if !verify {
            viewModel.verifyFingerprint(for: peerID)
            await drainMainQueue()
        }
        #expect(service.isTrustedAuthor(pubkey) == !verify)

        let invalidations = ObservationCounter()
        withObservationTracking {
            _ = service.trust(forNostrPubkey: pubkey)
        } onChange: {
            invalidations.increment()
        }

        if verify {
            viewModel.verifyFingerprint(for: peerID)
        } else {
            viewModel.unverifyFingerprint(for: peerID)
        }

        #expect(await TestHelpers.waitUntil { invalidations.value == 1 })
        #expect(service.isTrustedAuthor(pubkey) == verify)
    }

    @Test("PTTPreferences uses injected UserDefaults without touching UserDefaults.standard")
    func pttPreferencesUsesInjectedDefaults() {
        let defaults = makeIsolatedDefaults()
        let center = NotificationCenter()
        let prefs = PTTPreferences(userDefaults: defaults, notificationCenter: center)

        #expect(!prefs.liveVoiceEnabled)
        prefs.setLiveVoiceEnabled(true)
        #expect(prefs.liveVoiceEnabled)
        #expect(PTTSettings.liveVoiceEnabled(in: defaults))

        prefs.setChatAutoListenPolicy(.always, for: "peer:test")
        #expect(prefs.chatAutoListenPolicy(for: "peer:test") == .always)
        #expect(PTTSettings.chatAutoListenPolicy(for: "peer:test", in: defaults) == .always)
    }

    @Test("MeshEchoSettings supports injected UserDefaults")
    func meshEchoSettingsSupportsInjectedDefaults() {
        let defaults = makeIsolatedDefaults()
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(MeshEchoSettings.clearedThrough(in: defaults) == nil)
        MeshEchoSettings.setClearedThrough(stamp, in: defaults)
        #expect(MeshEchoSettings.clearedThrough(in: defaults) == stamp)
        MeshEchoSettings.reset(in: defaults)
        #expect(MeshEchoSettings.clearedThrough(in: defaults) == nil)
    }
}
