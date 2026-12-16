import BitFoundation
import Combine
import Foundation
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
    }

    private let chatViewModel: ChatViewModel
    private let models: AppEnvironmentModels
    private let dependencies: Dependencies
    private var cancellables = Set<AnyCancellable>()
    private var selectionNotificationClearSuppressionDepth = 0
    private var deferredSelectionClearPeerID: PeerID?

    private var conversations: ConversationStore { chatViewModel.conversations }

    init(chatViewModel: ChatViewModel, models: AppEnvironmentModels, dependencies: Dependencies) {
        self.chatViewModel = chatViewModel
        self.models = models
        self.dependencies = dependencies
        observeSelections()
    }

    private func observeSelections() {
        conversations.privatePeerSelections
            .sink { [weak self] peerID in
                guard let self else { return }
                if !self.chatViewModel.isAppActive || self.selectionNotificationClearSuppressionDepth > 0 {
                    self.deferredSelectionClearPeerID = peerID
                    return
                }
                self.deferredSelectionClearPeerID = nil
                self.clearDeliveredNotifications(forPrivatePeer: peerID)
            }
            .store(in: &cancellables)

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

    func checkForSharedContent() {
        let destination = SharedContentDestination.resolve(
            selectedPrivatePeerID: models.privateConversationModel.selectedPeerID,
            privateDisplayName: models.privateConversationModel.selectedHeaderState?.displayName,
            activeChannel: models.locationChannelsModel.selectedChannel
        )
        models.sharedContentImportModel.refresh(destination: destination)
    }

    func handleOpenURL(_ url: URL) {
        if url.scheme == "bitchat", url.host == "share" {
            checkForSharedContent()
            return
        }
        if let invite = FriendInvite.parse(url: url) {
            _ = chatViewModel.acceptFriendInvite(invite)
            return
        }
        if let crewInvite = CrewInvite.parse(url: url) {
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
            var openedPeerID: PeerID?
            withSuppressedSelectionNotificationClear {
                chatViewModel.startPrivateChat(with: peerID)
                if isSameConversation(peerID, as: conversations.selectedPrivatePeerID) {
                    openedPeerID = conversations.selectedPrivatePeerID
                }
                drainPendingPushAuthenticatedHandoffs(activeIdentity: nil, explicitOpenPeerID: openedPeerID)
            }
            if let openedPeerID {
                if selectionNotificationClearSuppressionDepth == 0 {
                    deferredSelectionClearPeerID = nil
                }
                conversations.requestPrivateLanding()
                clearDeliveredNotifications(forPrivatePeer: openedPeerID)
            } else {
                flushDeferredSelectionClearIfNeeded()
            }
        case .push(let handoffID):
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

    private func withSuppressedSelectionNotificationClear(_ body: () -> Void) {
        selectionNotificationClearSuppressionDepth += 1
        defer { selectionNotificationClearSuppressionDepth -= 1 }
        body()
    }

    @discardableResult
    private func flushDeferredSelectionClearIfNeeded() -> Bool {
        guard selectionNotificationClearSuppressionDepth == 0,
              chatViewModel.isAppActive,
              let deferredPeerID = deferredSelectionClearPeerID else {
            return false
        }
        deferredSelectionClearPeerID = nil
        guard isSameConversation(deferredPeerID, as: conversations.selectedPrivatePeerID) else {
            return false
        }
        clearDeliveredNotifications(forPrivatePeer: deferredPeerID)
        return true
    }

    private func openPush(handoffID: String?) {
        guard let identity = try? chatViewModel.idBridge.getCurrentNostrIdentity() else { return }
        var openedPeerID: PeerID?
        withSuppressedSelectionNotificationClear {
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
                let resolvedPeerID = ingestPushAuthenticatedHandoff(
                    handoff,
                    currentIdentity: identity,
                    targetPeerID: targetPeerID,
                    markAsRead: false
                ) ?? targetPeerID
                chatViewModel.startPrivateChat(with: resolvedPeerID)
                if isSameConversation(resolvedPeerID, as: conversations.selectedPrivatePeerID) {
                    let nonEmptyEmbeddedID = handoff.embeddedMessageID.flatMap { $0.isEmpty ? nil : $0 }
                    let nonEmptyRumorID = handoff.rumorID.flatMap { $0.isEmpty ? nil : $0 }
                    if let msgID = nonEmptyEmbeddedID ?? nonEmptyRumorID,
                       !chatViewModel.hasHandledRead(msgID, in: resolvedPeerID) {
                        conversations.recordSessionUnreadAnchor(msgID, for: .directPeer(resolvedPeerID))
                    }
                    chatViewModel.markPrivateChatRead(resolvedPeerID)
                    openedPeerID = resolvedPeerID
                }
            }

            // Bring in the rest of the burst before landing on the opened thread.
            drainPendingPushAuthenticatedHandoffs(activeIdentity: identity, explicitOpenPeerID: openedPeerID)
        }
        if let openedPeerID {
            if selectionNotificationClearSuppressionDepth == 0 {
                deferredSelectionClearPeerID = nil
            }
            conversations.requestPrivateLanding()
            clearDeliveredNotifications(forPrivatePeer: openedPeerID)
        } else {
            flushDeferredSelectionClearIfNeeded()
        }
    }

    func activateForegroundSelectionAndDrainPendingHandoffs() {
        let activePeerBeforeActivation = conversations.selectedPrivatePeerID
        let hadUnreadActivePeer = activePeerBeforeActivation.map {
            chatViewModel.hasUnreadMessages(for: $0)
        } ?? false

        withSuppressedSelectionNotificationClear {
            chatViewModel.handleDidBecomeActive()
            drainPendingPushAuthenticatedHandoffs(activeIdentity: nil, explicitOpenPeerID: nil)
        }

        if !flushDeferredSelectionClearIfNeeded(),
           selectionNotificationClearSuppressionDepth == 0,
           hadUnreadActivePeer,
           chatViewModel.isAppActive,
           let currentSelectedPeer = conversations.selectedPrivatePeerID ?? activePeerBeforeActivation {
            clearDeliveredNotifications(forPrivatePeer: currentSelectedPeer)
        }
    }

    func presentationOptions(
        forNotificationIdentifier identifier: String,
        userInfo: [AnyHashable: Any]
    ) -> UNNotificationPresentationOptions {
        // Suppress generic remote wake-up alerts while the app is already open
        // in the foreground (the live Nostr connection delivers the real message),
        // while still displaying explicit /v1/test-push probes.
        if (userInfo["bitchat_silent_control"] as? Bool) == true {
            return []
        }
        if (userInfo["bitchat_wakeup"] as? Bool) == true,
           (userInfo["event_id"] as? String) != "test-push" {
            return []
        }

        if identifier.hasPrefix("private-"), let peerID = PeerID(str: userInfo["peerID"] as? String) {
            if isSameConversation(peerID, as: conversations.selectedPrivatePeerID) {
                return []
            }
            return [.banner, .sound]
        }

        if identifier == "network-available" {
            return models.publicChatModel.isViewingNearbyMesh ? [] : [.banner, .sound]
        }

        if identifier.hasPrefix("mention-") {
            if let target = userInfo["target"] as? String,
               target == NotificationService.nearbyTargetValue {
                return models.publicChatModel.isViewingNearbyMesh ? [] : [.banner, .sound]
            }
            if let geohash = geohashFromDeepLink(userInfo["deeplink"] as? String),
               isActivelyViewingGeohashChat(geohash) {
                return []
            }
            return [.banner, .sound]
        }

        if identifier.hasPrefix("geo-activity-"),
           let geohash = geohashFromDeepLink(userInfo["deeplink"] as? String),
           isActivelyViewingGeohashChat(geohash) {
            return []
        }

        return [.banner, .sound]
    }

    private func authenticatedAliases(for peerID: PeerID) -> (noiseKeyPeerID: PeerID?, nostrPeerID: PeerID?) {
        let resolvedAliases = chatViewModel.peerUnreadAliases(for: peerID)
        let noiseKeyPeerID: PeerID? = if let resolvedNoiseKey = resolvedAliases.noiseKeyPeerID,
            !peerID.isGeoDM || resolvedAliases.nostrPeerID == peerID {
            resolvedNoiseKey
        } else {
            nil
        }
        let nostrPeerID: PeerID? = if !peerID.isGeoDM {
            resolvedAliases.nostrPeerID
        } else if resolvedAliases.nostrPeerID == peerID {
            peerID
        } else {
            nil
        }
        return (noiseKeyPeerID, nostrPeerID)
    }

    private func isSameConversation(_ peerID: PeerID, as selected: PeerID?) -> Bool {
        guard let selected else { return false }
        if selected == peerID { return true }
        guard !peerID.isGroup, !selected.isGroup else { return false }
        if chatViewModel.canonicalMuteKey(for: selected) == chatViewModel.canonicalMuteKey(for: peerID) {
            return true
        }
        let peerAliases = authenticatedAliases(for: peerID)
        let selectedAliases = authenticatedAliases(for: selected)
        if let peerNoise = peerAliases.noiseKeyPeerID, peerNoise == selectedAliases.noiseKeyPeerID {
            return true
        }
        if let peerNostr = peerAliases.nostrPeerID, peerNostr == selectedAliases.nostrPeerID {
            return true
        }
        return false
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
        var clearedUnreadPeers: Set<PeerID> = [peerID]
        if peerID.isGroup {
            threads.insert(NotificationService.groupThreadID(for: peerID))
        } else {
            var aliasPeerIDs: Set<PeerID> = [peerID]
            if peerID.prefix == .empty {
                aliasPeerIDs.insert(peerID.toShort())
            }
            let resolvedAliases = authenticatedAliases(for: peerID)
            if let noiseKeyPeerID = resolvedAliases.noiseKeyPeerID {
                aliasPeerIDs.insert(noiseKeyPeerID)
                if noiseKeyPeerID.prefix == .empty {
                    aliasPeerIDs.insert(noiseKeyPeerID.toShort())
                }
            }
            if !peerID.isGeoDM, let nostrPeerID = resolvedAliases.nostrPeerID {
                aliasPeerIDs.insert(nostrPeerID)
            }
            clearedUnreadPeers = aliasPeerIDs
            for alias in aliasPeerIDs {
                threads.insert(NotificationService.directThreadID(for: alias.id))
                threads.insert(NotificationService.verificationThreadID(for: alias))
                if !alias.isGeoDM {
                    threads.insert(NotificationService.directThreadID(for: chatViewModel.canonicalMuteKey(for: alias)))
                }
            }
        }
        if models.privateInboxModel.unreadPeerIDs.subtracting(clearedUnreadPeers).isEmpty {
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
    ) -> PeerID? {
        guard handoff.isGroupMessage != true else { return nil }
        let senderHex = handoff.senderPubkeyHex.lowercased()
        chatViewModel.registerNostrKeyMapping(senderHex, for: targetPeerID)
        guard let content = handoff.decryptedContent, !content.isEmpty else {
            return targetPeerID
        }
        let createdAt = handoff.rumorTimestamp.map { Date(timeIntervalSince1970: TimeInterval($0)) } ?? Date()
        if handoff.isBitChatEmbedded == true {
            let messageID = handoff.embeddedMessageID.flatMap { $0.isEmpty ? nil : $0 }
                ?? handoff.rumorID.flatMap { $0.isEmpty ? nil : $0 }
                ?? UUID().uuidString
            return chatViewModel.ingestPushDecryptedBitChatMessage(
                messageID: messageID,
                content: content,
                senderPubkeyHex: senderHex,
                peerID: targetPeerID,
                timestamp: createdAt,
                isLegacyV2: handoff.isLegacyV2 ?? true,
                markAsRead: markAsRead
            )
        } else {
            let rumorID = handoff.rumorID.flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString
            chatViewModel.ingestPushDecryptedStandardNIP17Message(
                messageID: rumorID,
                content: content,
                senderPubkeyHex: senderHex,
                peerID: targetPeerID,
                recipientPubkeyHex: currentIdentity.publicKeyHex,
                timestamp: createdAt,
                markAsRead: markAsRead
            )
            return targetPeerID
        }
    }

    func drainPendingHandoffs() {
        drainPendingPushAuthenticatedHandoffs(activeIdentity: nil, explicitOpenPeerID: nil)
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
        withSuppressedSelectionNotificationClear {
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
            if explicitOpenPeerID == nil,
               landedOpenPeer,
               chatViewModel.isAppActive,
               let targetPeerID = conversations.selectedPrivatePeerID ?? openPeerID,
               deferredSelectionClearPeerID.map({ !isSameConversation($0, as: targetPeerID) }) ?? true {
                deferredSelectionClearPeerID = targetPeerID
            }
        }
        if landedOpenPeer {
            conversations.requestPrivateLanding()
        }
        if explicitOpenPeerID == nil {
            flushDeferredSelectionClearIfNeeded()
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
