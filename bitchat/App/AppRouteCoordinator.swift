import BitFoundation
import Combine
import Foundation
import Observation
import UserNotifications
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Routes links, notification taps and share-extension content to the same
/// conversation models. Observing selection here also clears notifications
/// when the user reaches a destination by navigating inside the app.
@MainActor
final class AppRouteCoordinator {
    struct Dependencies {
        let clearDeliveredNotifications: (Set<String>) -> Void
        let clearDeliveredNotificationIDs: ([String]) -> Void
        let consumePushAuthenticatedHandoff: (String, String, Data) -> PushAuthenticatedHandoff?
        let drainPushAuthenticatedHandoffs: (String, Data) -> [PushAuthenticatedHandoff]
        let addCrewInviteFavorite: (Data, String?, String) -> Void
        let pushHandoffStoreWaitTimeout: () -> TimeInterval

        init(
            clearDeliveredNotifications: @escaping (Set<String>) -> Void,
            clearDeliveredNotificationIDs: @escaping ([String]) -> Void,
            consumePushAuthenticatedHandoff: @escaping (String, String, Data) -> PushAuthenticatedHandoff?,
            drainPushAuthenticatedHandoffs: @escaping (String, Data) -> [PushAuthenticatedHandoff],
            addCrewInviteFavorite: @escaping (Data, String?, String) -> Void,
            pushHandoffStoreWaitTimeout: @escaping () -> TimeInterval = { 5.0 }
        ) {
            self.clearDeliveredNotifications = clearDeliveredNotifications
            self.clearDeliveredNotificationIDs = clearDeliveredNotificationIDs
            self.consumePushAuthenticatedHandoff = consumePushAuthenticatedHandoff
            self.drainPushAuthenticatedHandoffs = drainPushAuthenticatedHandoffs
            self.addCrewInviteFavorite = addCrewInviteFavorite
            self.pushHandoffStoreWaitTimeout = pushHandoffStoreWaitTimeout
        }
    }

    private let chatViewModel: ChatViewModel
    private let models: AppEnvironmentModels
    private let dependencies: Dependencies
    private var cancellables = Set<AnyCancellable>()
    private var lastObservedPrivatePeerID: PeerID?
    private var pendingHandoffDrainTask: Task<Void, Never>?
    private var pendingHandoffDrainGeneration: UInt64 = 0

    private var conversations: ConversationStore { chatViewModel.conversations }

    init(chatViewModel: ChatViewModel, models: AppEnvironmentModels, dependencies: Dependencies) {
        self.chatViewModel = chatViewModel
        self.models = models
        self.dependencies = dependencies
        observeSelections()
    }

    private func observeSelections() {
        lastObservedPrivatePeerID = conversations.selectedPrivatePeerID
        observeSelectedPrivatePeer()

        models.locationChannelsModel.selectedChannelPublisher
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] channel in
                guard let self, case .location(let geoChannel) = channel else { return }
                self.dependencies.clearDeliveredNotifications([
                    NotificationService.geohashThreadID(for: geoChannel.geohash)
                ])
            }
            .store(in: &cancellables)
    }

    private func observeSelectedPrivatePeer() {
        withObservationTracking {
            _ = conversations.selectedPrivatePeerID
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let peerID = self.conversations.selectedPrivatePeerID
                self.observeSelectedPrivatePeer()
                guard peerID != self.lastObservedPrivatePeerID else { return }
                self.lastObservedPrivatePeerID = peerID
                if let peerID {
                    self.clearDeliveredNotifications(forPrivatePeer: peerID)
                }
            }
        }
    }

    func checkForSharedContent() {
        let destination = SharedContentDestination.resolve(
            selectedPrivatePeerID: models.privateConversationModel.selectedPeerID,
            privateDisplayName: models.privateConversationModel.selectedHeaderState?.displayName,
            activeChannel: models.locationChannelsModel.selectedChannel
        )
        models.sharedContentImportModel.refresh(destination: destination)
    }

    /// Adds the crew link's inviter as a favorite, so they can add us to the
    /// crew. Runs from the Add button in Add Friend, not on opening the link.
    /// Returns why the link was refused, so that sheet can show it.
    func acceptCrewInvite(_ crewInvite: CrewInvite) -> FriendInviteError? {
        // Like an invite link, a crew link does not replace a stored npub,
        // and stored npubs are compared only after their stores finish loading.
        guard chatViewModel.nostrBindingStoresLoaded else {
            chatViewModel.runAfterNostrBindingStoresLoad { [weak self] in
                // The sheet is closed by now.
                guard let self, let refusal = self.addCrewInviter(crewInvite) else { return }
                self.chatViewModel.addSystemMessage(refusal.localizedDescription)
            }
            return nil
        }
        return addCrewInviter(crewInvite)
    }

    private func addCrewInviter(_ crewInvite: CrewInvite) -> FriendInviteError? {
        let decision = chatViewModel.nostrBindingDecision(
            noiseKey: crewInvite.inviterNoisePublicKey,
            signingKey: crewInvite.inviterSigningPublicKey,
            nostrNpub: crewInvite.inviterNostrNpub,
            hasVerifiedEd25519Binding: crewInvite.hasVerifiedEd25519Binding
        )
        guard decision == .allowed else {
            return decision == .needsVerification
                ? .identityNotVerified(nickname: crewInvite.inviterNickname)
                : .invalidLink
        }
        dependencies.addCrewInviteFavorite(
            crewInvite.inviterNoisePublicKey,
            crewInvite.inviterNostrNpub,
            crewInvite.inviterNickname
        )
        chatViewModel.addSystemMessage(
            String(
                format: String(localized: "crew.invite.accepted", defaultValue: "Added %@ for crew #%@ — they can now add you over mesh or Nostr", comment: "System notice after opening a Crew invite link"),
                locale: .current,
                crewInvite.inviterNickname,
                crewInvite.groupName
            )
        )
        return nil
    }

    func handleOpenURL(_ url: URL, inviteSceneID: UUID? = nil) {
        guard chatViewModel.networkActivationAllowed else { return }
        if url.scheme == "bitchat", url.host == "share" {
            checkForSharedContent()
            return
        }
        if FriendInvite.parse(url: url) != nil || CrewInvite.parse(url: url) != nil {
            // Show the friend or crew invite in Add Friend; its Add button
            // accepts it, the same step as for a pasted link.
            models.appChromeModel.requestFriendInviteConfirmation(url.absoluteString, sceneID: inviteSceneID)
            return
        }
        if url.scheme?.lowercased() == "bitchat",
           url.host?.lowercased() == "geohash" {
            let geohash = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            if Geohash.isValidGeohash(geohash) {
                models.appChromeModel.dismissWalkieTalkie()
                chatViewModel.endPrivateChat()
                models.appChromeModel.requestPlaceChatMode()
                models.locationChannelsModel.teleport(to: geohash)
                models.publicChatModel.requestLanding()
                dependencies.clearDeliveredNotifications([NotificationService.geohashThreadID(for: geohash)])
            }
        }
    }

    func handle(_ route: NotificationResponseRoute) {
        switch route {
        case .wave:
            chatViewModel.sendMeshWave()
        case .privateChat(let peerID):
            showChats()
            chatViewModel.startPrivateChat(with: peerID)
            conversations.requestPrivateLanding()
            clearDeliveredNotifications(forPrivatePeer: peerID)
        case .push(let handoffID):
            guard chatViewModel.backgroundWakeStoresAreReady else { return }
            showChats()
            openPush(handoffID: handoffID)
        case .nearby:
            models.appChromeModel.dismissWalkieTalkie()
            chatViewModel.endPrivateChat()
            models.locationChannelsModel.select(.mesh)
            models.appChromeModel.requestRootTab(.nearby)
            models.publicChatModel.requestLanding()
            dependencies.clearDeliveredNotifications([
                NotificationService.nearbyThreadID,
                NotificationService.meshMentionsThreadID
            ])
        case .localLink(let url):
            if url.scheme?.lowercased() == "bitchat" {
                handleOpenURL(url)
            } else {
                openExternalURL(url)
            }
        }
    }

    private func showChats() {
        models.appChromeModel.dismissWalkieTalkie()
        models.appChromeModel.requestRootTab(.chats)
    }

    private func openPush(handoffID: String?) {
        guard let identity = try? chatViewModel.idBridge.getCurrentNostrIdentity() else { return }
        var openedPeerID: PeerID?
        if let handoffID,
           let handoff = dependencies.consumePushAuthenticatedHandoff(
               handoffID,
               identity.publicKeyHex.lowercased(),
               identity.privateKey
           ), handoff.isGroupMessage != true {
            let senderHex = handoff.senderPubkeyHex.lowercased()
            let targetPeerID = chatViewModel.accountDMConversationKey(
                for: senderHex, fallback: PeerID(str: handoff.peerID)
            )
            let ingested = ingestPushAuthenticatedHandoff(
                handoff,
                currentIdentity: identity,
                targetPeerID: targetPeerID,
                markAsRead: false
            )
            let resolvedPeerID = ingested?.peerID ?? targetPeerID
            chatViewModel.startPrivateChat(with: resolvedPeerID)
            if let msgID = ingested?.messageID ?? handoff.preferredMessageID,
               !chatViewModel.hasHandledRead(msgID, in: resolvedPeerID) {
                conversations.recordSessionUnreadAnchor(msgID, for: .directPeer(resolvedPeerID))
            }
            chatViewModel.markPrivateChatRead(resolvedPeerID)
            openedPeerID = resolvedPeerID
        }

        // Bring in the rest of the burst before landing on the opened thread.
        drainPendingPushAuthenticatedHandoffs(activeIdentity: identity, explicitOpenPeerID: openedPeerID)
        if let openedPeerID {
            conversations.requestPrivateLanding()
            clearDeliveredNotifications(forPrivatePeer: openedPeerID)
        }
    }

    func presentationOptions(
        forNotificationIdentifier identifier: String,
        userInfo: [AnyHashable: Any]
    ) -> UNNotificationPresentationOptions {
        presentationOptions(
            forNotificationIdentifier: identifier,
            payload: NotificationPayload(userInfo: userInfo)
        )
    }

    func presentationOptions(
        forNotificationIdentifier identifier: String,
        payload: NotificationPayload
    ) -> UNNotificationPresentationOptions {
        // Suppress generic remote wake-up alerts while the app is already open
        // in the foreground (the live Nostr connection delivers the real message),
        // while still displaying explicit /v1/test-push probes.
        if payload.isSilentControl {
            return []
        }
        if payload.isWakeup,
           payload.eventID != "test-push" {
            return []
        }

        if identifier.hasPrefix("private-"), let peerID = PeerID(str: payload.peerID) {
            if isSameConversation(peerID, as: conversations.selectedPrivatePeerID) {
                return []
            }
            return [.banner, .sound]
        }

        if identifier == "network-available" {
            return models.publicChatModel.isViewingNearbyMesh ? [] : [.banner, .sound]
        }

        if identifier.hasPrefix("mention-") {
            if let target = payload.target,
               target == NotificationService.nearbyTargetValue {
                return models.publicChatModel.isViewingNearbyMesh ? [] : [.banner, .sound]
            }
            if let geohash = geohashFromDeepLink(payload.deepLink),
               isActivelyViewingGeohashChat(geohash) {
                return []
            }
            return [.banner, .sound]
        }

        if identifier.hasPrefix("geo-activity-"),
           let geohash = geohashFromDeepLink(payload.deepLink),
           isActivelyViewingGeohashChat(geohash) {
            return []
        }

        return [.banner, .sound]
    }

    private func isSameConversation(_ peerID: PeerID, as selected: PeerID?) -> Bool {
        guard let selected else { return false }
        if selected == peerID { return true }
        guard !peerID.isGroup, !selected.isGroup else { return false }
        return chatViewModel.canonicalMuteKey(for: selected) == chatViewModel.canonicalMuteKey(for: peerID)
    }

    private func isActivelyViewingGeohashChat(_ geohash: String) -> Bool {
        guard conversations.selectedPrivatePeerID == nil,
              let visibleGeohash = models.appChromeModel.visibleGeohashChat else {
            return false
        }
        return visibleGeohash.lowercased() == geohash.lowercased()
    }

    private func geohashFromDeepLink(_ deepLink: String?) -> String? {
        guard let deepLink,
              let url = URL(string: deepLink),
              url.scheme?.lowercased() == "bitchat",
              url.host?.lowercased() == "geohash" else {
            return nil
        }
        let gh = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        return gh.isEmpty ? nil : gh
    }

    func clearSuppressedExtensionNotifications() {
        clearDeliveredNotifications(threads: [NotificationServiceProcessor.suppressedThreadID])
    }

    private func clearDeliveredNotifications(forPrivatePeer peerID: PeerID) {
        var threads: Set<String> = [
            NotificationService.directThreadID(for: peerID.id),
            NotificationService.verificationThreadID(for: peerID),
            NotificationServiceProcessor.suppressedThreadID
        ]
        if peerID.isGroup {
            threads.insert(NotificationService.groupThreadID(for: peerID))
        } else {
            threads.insert(NotificationService.directThreadID(for: chatViewModel.canonicalMuteKey(for: peerID)))
        }
        if models.privateInboxModel.unreadPeerIDs.isEmpty {
            threads.insert(NotificationServiceProcessor.genericPrivateThreadID)
        }
        clearDeliveredNotifications(threads: threads)
    }

    private func clearDeliveredNotifications(threads: Set<String>) {
        let staleIDs = PushNotificationExtensionBridge.drainSuppressedRequestIDs()
        if !staleIDs.isEmpty {
            dependencies.clearDeliveredNotificationIDs(staleIDs)
        }
        dependencies.clearDeliveredNotifications(threads)
    }

    @discardableResult
    private func ingestPushAuthenticatedHandoff(
        _ handoff: PushAuthenticatedHandoff,
        currentIdentity: NostrIdentity,
        targetPeerID: PeerID,
        markAsRead: Bool
    ) -> (peerID: PeerID, messageID: String?)? {
        guard handoff.isGroupMessage != true else { return nil }
        let senderHex = handoff.senderPubkeyHex.lowercased()
        chatViewModel.registerNostrKeyMapping(senderHex, for: targetPeerID)
        guard let content = handoff.decryptedContent, !content.isEmpty else {
            return (targetPeerID, handoff.preferredMessageID)
        }
        let createdAt = handoff.rumorTimestamp.map { Date(timeIntervalSince1970: TimeInterval($0)) } ?? Date()
        let messageID = handoff.preferredMessageID ?? UUID().uuidString
        if handoff.isBitChatEmbedded == true {
            let resolvedPeerID = chatViewModel.ingestPushDecryptedBitChatMessage(
                messageID: messageID,
                content: content,
                senderPubkeyHex: senderHex,
                peerID: targetPeerID,
                timestamp: createdAt,
                isLegacyV2: handoff.isLegacyV2 ?? true,
                markAsRead: markAsRead
            )
            return (resolvedPeerID, messageID)
        } else {
            chatViewModel.ingestPushDecryptedStandardNIP17Message(
                messageID: messageID,
                content: content,
                senderPubkeyHex: senderHex,
                peerID: targetPeerID,
                recipientPubkeyHex: currentIdentity.publicKeyHex,
                timestamp: createdAt,
                markAsRead: markAsRead
            )
            return (targetPeerID, messageID)
        }
    }

    func cancelPendingHandoffDrain() {
        pendingHandoffDrainGeneration &+= 1
        pendingHandoffDrainTask?.cancel()
        pendingHandoffDrainTask = nil
    }

    /// Drains sealed push handoffs from the App Group ONLY after persisted
    /// Noise/Nostr binding and history stores have finished loading so
    /// `accountDMConversationKey` maps incoming messages onto canonical 64-hex
    /// Noise threads instead of splitting into `nostr_` aliases and starving a
    /// cold-launch notification tap awaiting store readiness.
    func drainPendingHandoffs() {
        guard chatViewModel.networkActivationAllowed else { return }
        if chatViewModel.backgroundWakeStoresAreReady {
            drainPendingPushAuthenticatedHandoffs(activeIdentity: nil, explicitOpenPeerID: nil)
            return
        }
        guard pendingHandoffDrainTask == nil else { return }
        pendingHandoffDrainGeneration &+= 1
        let drainGen = pendingHandoffDrainGeneration
        let timeoutSeconds = dependencies.pushHandoffStoreWaitTimeout()
        pendingHandoffDrainTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.pendingHandoffDrainGeneration == drainGen {
                    self.pendingHandoffDrainTask = nil
                }
            }
            let ready = await self.chatViewModel.waitForBackgroundWakeStoresReady(
                timeoutSeconds: timeoutSeconds
            )
            guard ready,
                  !Task.isCancelled,
                  self.pendingHandoffDrainGeneration == drainGen,
                  self.chatViewModel.networkActivationAllowed else {
                return
            }
            self.drainPendingPushAuthenticatedHandoffs(activeIdentity: nil, explicitOpenPeerID: nil)
        }
    }

    private func drainPendingPushAuthenticatedHandoffs(
        activeIdentity: NostrIdentity?,
        explicitOpenPeerID: PeerID?
    ) {
        guard chatViewModel.networkActivationAllowed,
              let identity = activeIdentity ?? (try? chatViewModel.idBridge.getCurrentNostrIdentity()) else {
            return
        }
        let expectedRecipient = identity.publicKeyHex.lowercased()
        let pending = dependencies.drainPushAuthenticatedHandoffs(expectedRecipient, identity.privateKey)
        guard !pending.isEmpty else { return }

        let openPeerID = explicitOpenPeerID ?? (chatViewModel.isAppActive ? conversations.selectedPrivatePeerID : nil)
        var landedOpenPeer = false
        for handoff in pending {
            guard handoff.isGroupMessage != true else { continue }
            let senderHex = handoff.senderPubkeyHex.lowercased()
            let targetPeerID = chatViewModel.accountDMConversationKey(
                for: senderHex, fallback: PeerID(str: handoff.peerID)
            )
            let isViewingTarget = isSameConversation(targetPeerID, as: openPeerID)
            _ = ingestPushAuthenticatedHandoff(
                handoff,
                currentIdentity: identity,
                targetPeerID: targetPeerID,
                markAsRead: isViewingTarget
            )
            if isViewingTarget {
                landedOpenPeer = true
            }
        }
        if landedOpenPeer {
            conversations.requestPrivateLanding()
        }
    }

    private func openExternalURL(_ url: URL) {
        #if os(iOS)
        UIApplication.shared.open(url)
        #else
        NSWorkspace.shared.open(url)
        #endif
    }
}
