//
// DeliveredAlertRemovalTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import Foundation
import Testing
import UserNotifications
@testable import bitchat

@Suite("Delivered alerts follow the privacy switches")
@MainActor
struct DeliveredAlertRemovalTests {
    /// Records what the app asks the system notification center to remove.
    private final class Removals {
        var allDelivered = 0
        var allPending = 0
        var threads: [Set<String>] = []
        var pastTimers: [[NotificationService.DeliveredAlertExpiry]] = []

        var removedThreads: Set<String> {
            threads.reduce(into: Set<String>()) { $0.formUnion($1) }
        }

        /// The cutoffs last given for the threads of `peer`.
        func latestCutoffs(for peer: PeerID) -> [Date] {
            let thread = NotificationService.directThreadID(for: peer.id)
            return (pastTimers.last ?? [])
                .filter { $0.threadIdentifiers.contains(thread) }
                .map(\.deliveredBefore)
        }

        /// The threads that the last timer pass removes alerts from.
        var latestPastTimerThreads: Set<String> {
            (pastTimers.last ?? []).reduce(into: Set<String>()) { $0.formUnion($1.threadIdentifiers) }
        }

        func makeService(postGeneration: NotificationPostGeneration = NotificationPostGeneration()) -> NotificationService {
            var dependencies = NotificationService.Dependencies.noop
            dependencies.removeAllDelivered = { self.allDelivered += 1 }
            dependencies.removeAllPending = { self.allPending += 1 }
            dependencies.removeDeliveredForThreads = { self.threads.append($0) }
            dependencies.removeDeliveredPastTimers = { self.pastTimers.append($0) }
            return NotificationService(
                isRunningTestsProvider: { false },
                dependencies: dependencies,
                postGeneration: postGeneration
            )
        }
    }

    private struct Harness {
        let viewModel: ChatViewModel
        let removals: Removals
        let cleanUp: () -> Void
    }

    /// - Parameters:
    ///   - keepsIdentities: The identity manager keeps the keys of the peers
    ///     it is told about. A verified group member is checked against them.
    ///   - seedHistory: Writes the history file of an earlier session before
    ///     the view model launches over it.
    private func makeHarness(
        keepsIdentities: Bool = false,
        seedHistory: (EncryptedHistoryStore) -> Void = { _ in }
    ) -> Harness {
        let removals = Removals()
        let keychain = MockKeychain()
        let identityManager: SecureIdentityStateManagerProtocol = keepsIdentities
            ? SecureIdentityStateManager(keychain)
            : MockIdentityManager(keychain)
        let suiteName = "delivered-alerts-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let historyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("delivered-alerts-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("history.enc")
        seedHistory(EncryptedHistoryStore(
            keychain: keychain,
            fileURL: historyURL,
            persistenceEnabledProvider: { true }
        ))
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            identityManager: identityManager,
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            readReceiptsDefaults: defaults,
            encryptedHistoryStore: EncryptedHistoryStore(
                keychain: keychain,
                fileURL: historyURL,
                persistenceEnabledProvider: { true }
            ),
            notificationService: removals.makeService()
        )
        return Harness(viewModel: viewModel, removals: removals) {
            try? FileManager.default.removeItem(at: historyURL.deletingLastPathComponent())
            defaults.removePersistentDomain(forName: suiteName)
        }
    }

    private func message(_ id: String, from peer: PeerID, at timestamp: Date) -> BitchatMessage {
        BitchatMessage(
            id: id,
            sender: "Alice",
            content: "text",
            timestamp: timestamp,
            isRelay: false,
            isPrivate: true,
            senderPeerID: peer
        )
    }

    @Test("Switching to Stealth Mode removes every delivered and pending alert")
    func stealthSwitchRemovesEveryDeliveredAndPendingAlert() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = "delivered-alerts-stealth-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let removals = Removals()
            let notifications = removals.makeService()
            let activation = makeIsolatedNetworkActivation(storage: defaults)

            PrivacyModeSettings.applyMode(
                .everyday,
                in: defaults,
                networkActivation: activation,
                notificationService: notifications
            )
            #expect(removals.allDelivered == 0)
            #expect(removals.allPending == 0)

            PrivacyModeSettings.applyMode(
                .stealth,
                in: defaults,
                networkActivation: activation,
                notificationService: notifications
            )
            #expect(removals.allDelivered == 1)
            #expect(removals.allPending == 1)
        }
    }

    @Test("Deleting a conversation removes its delivered alerts")
    func deletingConversationRemovesItsDeliveredAlerts() {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        let viewModel = harness.viewModel
        let peer = PeerID(str: "aabbccddeeff0011")
        _ = viewModel.conversations.append(message("m1", from: peer, at: Date()), to: .directPeer(peer))

        viewModel.deleteInboxConversation(peerID: peer, pinKey: peer.id, isGroup: false)

        #expect(viewModel.conversations.conversationsByID[.directPeer(peer)] == nil)
        #expect(harness.removals.removedThreads.contains(NotificationService.directThreadID(for: peer.id)))
        #expect(harness.removals.removedThreads.contains(NotificationService.verificationThreadID(for: peer)))
    }

    @Test("Removing a group chat removes its delivered alerts")
    func removingGroupChatRemovesItsDeliveredAlerts() {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        let viewModel = harness.viewModel
        let group = PeerID(str: "group_11223344556677889900aabbccddeeff")
        _ = viewModel.conversations.append(message("m1", from: group, at: Date()), to: .directPeer(group))

        viewModel.removePrivateChat(group)

        #expect(viewModel.conversations.conversationsByID[.directPeer(group)] == nil)
        #expect(harness.removals.removedThreads.contains(NotificationService.groupThreadID(for: group)))
    }

    @Test("Switching a conversation to RAM-only removes its delivered alerts")
    func switchingConversationToRAMOnlyRemovesItsDeliveredAlerts() {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        let viewModel = harness.viewModel
        let peer = PeerID(str: "aabbccddeeff0022")
        let other = PeerID(str: "aabbccddeeff0033")
        _ = viewModel.conversations.append(message("m1", from: peer, at: Date()), to: .directPeer(peer))

        viewModel.setDisappearingTimer(.hours24, for: other)
        #expect(harness.removals.threads.isEmpty)

        viewModel.setDisappearingTimer(.ephemeral, for: peer)

        #expect(harness.removals.removedThreads.contains(NotificationService.directThreadID(for: peer.id)))
        #expect(!harness.removals.removedThreads.contains(NotificationService.directThreadID(for: other.id)))
    }

    /// The push extension groups a favorite's alerts under the full Noise key,
    /// while a mesh chat with the same person has the short peer ID.
    @Test("The alerts of a favorite are also removed under the full Noise key")
    func favoriteAlertsAreRemovedUnderFullNoiseKey() async {
        await SharedStateTestGate.shared.withSharedAccess {
            let harness = makeHarness()
            defer { harness.cleanUp() }
            let viewModel = harness.viewModel
            let noiseKey = TestHelpers.generateRandomData(length: 32)
            let peer = PeerID(publicKey: noiseKey)
            let extensionThread = NotificationService.directThreadID(for: PeerID(hexData: noiseKey).id)
            FavoritesPersistenceService.shared.addFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: TestHelpers.generateRandomData(length: 32).hexEncodedString(),
                peerNickname: "Alice"
            )
            defer { FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: noiseKey) }

            viewModel.encryptedHistoryStore.setTimer(.hours24, for: peer)
            viewModel.pruneAllExpiredPrivateMessages()
            #expect(harness.removals.pastTimers.last?.contains { $0.threadIdentifiers.contains(extensionThread) } == true)

            viewModel.setDisappearingTimer(.ephemeral, for: peer)
            #expect(harness.removals.removedThreads.contains(extensionThread))
        }
    }

    @Test("A timer that expires the last message of a conversation removes its delivered alerts")
    func timerThatEmptiesConversationRemovesItsDeliveredAlerts() {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        let viewModel = harness.viewModel
        let peer = PeerID(str: "aabbccddeeff0044")
        let now = Date()
        _ = viewModel.conversations.append(
            message("old", from: peer, at: now.addingTimeInterval(-25 * 3_600)),
            to: .directPeer(peer)
        )
        viewModel.encryptedHistoryStore.setTimer(.hours24, for: peer)

        viewModel.pruneAllExpiredPrivateMessages(now: now)

        #expect(viewModel.conversations.conversationsByID[.directPeer(peer)]?.messages.isEmpty ?? true)
        #expect(harness.removals.removedThreads.contains(NotificationService.directThreadID(for: peer.id)))
    }

    @Test("Hiding message previews removes every delivered and pending alert")
    func hidingPreviewsRemovesEveryDeliveredAndPendingAlert() {
        let suiteName = "delivered-alerts-previews-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let removals = Removals()
        let notifications = removals.makeService()

        NotificationPrivacySettings.setHideMessagePreviews(false, in: defaults, notificationService: notifications)
        #expect(removals.allDelivered == 0)
        #expect(removals.allPending == 0)

        NotificationPrivacySettings.setHideMessagePreviews(true, in: defaults, notificationService: notifications)
        #expect(NotificationPrivacySettings.hideMessagePreviews(in: defaults))
        #expect(removals.allDelivered == 1)
        #expect(removals.allPending == 1)
    }

    @Test("Turning local history off removes every delivered and pending alert")
    func turningHistoryOffRemovesEveryDeliveredAndPendingAlert() {
        let suiteName = "delivered-alerts-history-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let removals = Removals()
        let notifications = removals.makeService()

        PrivacyModeSettings.setPersistPrivateHistory(
            true,
            in: defaults,
            notificationCenter: NotificationCenter(),
            notificationService: notifications
        )
        #expect(removals.allDelivered == 0)
        #expect(removals.allPending == 0)

        PrivacyModeSettings.setPersistPrivateHistory(
            false,
            in: defaults,
            notificationCenter: NotificationCenter(),
            notificationService: notifications
        )
        #expect(removals.allDelivered == 1)
        #expect(removals.allPending == 1)
    }

    @Test("A privacy clear takes back a post that was still on its way")
    func privacyClearInvalidatesPostsInFlight() {
        let generation = NotificationPostGeneration()
        let postedIn = generation.current
        let removals = Removals()

        removals.makeService(postGeneration: generation).clearAllNotificationsForPrivacyChange()

        #expect(!generation.isCurrent(postedIn))
        #expect(removals.allDelivered == 1)
        #expect(removals.allPending == 1)
    }

    @Test("An expiry pass removes the alerts of a timer chat that were delivered before its cutoff")
    func expiryPassRemovesAlertsDeliveredBeforeCutoff() {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        let viewModel = harness.viewModel
        let peer = PeerID(str: "aabbccddeeff0055")
        let untimed = PeerID(str: "aabbccddeeff0066")
        let now = Date()
        _ = viewModel.conversations.append(
            message("old", from: peer, at: now.addingTimeInterval(-25 * 3_600)),
            to: .directPeer(peer)
        )
        _ = viewModel.conversations.append(
            message("fresh", from: peer, at: now.addingTimeInterval(-60)),
            to: .directPeer(peer)
        )
        _ = viewModel.conversations.append(message("m1", from: untimed, at: now), to: .directPeer(untimed))
        viewModel.encryptedHistoryStore.setTimer(.hours24, for: peer)

        viewModel.pruneAllExpiredPrivateMessages(now: now)

        #expect(viewModel.conversations.conversationsByID[.directPeer(peer)]?.messages.map(\.id) == ["fresh"])
        #expect(harness.removals.latestCutoffs(for: peer) == [now.addingTimeInterval(-24 * 3_600)])
        #expect(harness.removals.latestCutoffs(for: untimed).isEmpty)
        // The chat still has a message, so its newer alerts stay.
        #expect(!harness.removals.removedThreads.contains(NotificationService.directThreadID(for: peer.id)))

        // A later pass that expires no message still removes alerts that have
        // meanwhile been on screen for the length of the timer.
        let later = now.addingTimeInterval(3_600)
        viewModel.pruneAllExpiredPrivateMessages(now: later)
        #expect(harness.removals.latestCutoffs(for: peer) == [later.addingTimeInterval(-24 * 3_600)])
    }

    @Test("A launch removes the alerts of a timer chat that expired while the app was closed")
    func launchRemovesAlertsThatExpiredWhileClosed() async {
        let peer = PeerID(str: "aabbccddeeff0077")
        let beforeLaunch = Date()
        let harness = makeHarness { earlierSession in
            let conversations = ConversationStore()
            _ = conversations.append(
                message("fresh", from: peer, at: beforeLaunch.addingTimeInterval(-60)),
                to: .directPeer(peer)
            )
            earlierSession.setTimer(.hours24, for: peer)
            earlierSession.save(from: conversations, nostrKeyMapping: [:], synchronous: true)
        }
        defer { harness.cleanUp() }
        let viewModel = harness.viewModel

        let restored = await TestHelpers.waitUntil(
            {
                !viewModel.encryptedHistoryStore.isLoadInFlight
                    && viewModel.conversations.conversationsByID[.directPeer(peer)]?.messages.map(\.id) == ["fresh"]
            },
            timeout: TestConstants.settleTimeout
        )

        #expect(restored)
        let cutoff = harness.removals.latestCutoffs(for: peer).first
        #expect(cutoff.map { $0 >= beforeLaunch.addingTimeInterval(-24 * 3_600) && $0 <= Date().addingTimeInterval(-24 * 3_600) } == true)
    }

    @Test("An alert is past its timer only in the chat's own threads and only before the cutoff")
    func alertIsPastTimerOnlyInOwnThreadsBeforeCutoff() {
        let peer = PeerID(str: "aabbccddeeff0088")
        let cutoff = Date()
        let expiries = [NotificationService.DeliveredAlertExpiry(
            threadIdentifiers: [NotificationService.directThreadID(for: peer.id)],
            deliveredBefore: cutoff
        )]
        let own = UNMutableNotificationContent()
        own.threadIdentifier = NotificationService.directThreadID(for: peer.id)
        let redacted = UNMutableNotificationContent()
        redacted.threadIdentifier = NotificationService.redactedPrivateThreadID
        redacted.userInfo = ["peerID": peer.id]
        let other = UNMutableNotificationContent()
        other.threadIdentifier = NotificationService.directThreadID(for: "aabbccddeeff0099")

        let before = cutoff.addingTimeInterval(-1)
        let after = cutoff.addingTimeInterval(1)
        #expect(NotificationService.isPastTimer(content: own, deliveredAt: before, expiries: expiries))
        #expect(NotificationService.isPastTimer(content: redacted, deliveredAt: before, expiries: expiries))
        #expect(!NotificationService.isPastTimer(content: own, deliveredAt: after, expiries: expiries))
        #expect(!NotificationService.isPastTimer(content: other, deliveredAt: before, expiries: expiries))
    }

    /// Where the app knows the Nostr key of a contact from.
    enum NostrKeySource: CaseIterable, Sendable {
        case keyMapping, favorite, learnedRoute, verifiedGroupMember
    }

    /// The push extension files a sender it has no peer ID for under the
    /// sender's Nostr key, and a push alert with hidden previews resolves to
    /// that thread. The chat has the short peer ID or the full Noise key of
    /// that contact, and the key mapping of a chat is gone after a relaunch
    /// once its messages are.
    @Test(
        "The alerts of a contact are also removed under its Nostr key",
        arguments: NostrKeySource.allCases, [false, true]
    )
    func contactAlertsAreRemovedUnderNostrKey(knownFrom source: NostrKeySource, chatHasFullNoiseKey: Bool) async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let harness = makeHarness(keepsIdentities: source == .verifiedGroupMember)
            defer { harness.cleanUp() }
            let viewModel = harness.viewModel
            let noiseKey = TestHelpers.generateRandomData(length: 32)
            let peer = chatHasFullNoiseKey ? PeerID(hexData: noiseKey) : PeerID(publicKey: noiseKey)
            let nostrKey = TestHelpers.generateRandomData(length: 32).hexEncodedString()
            let extensionThread = NotificationService.directThreadID(for: PeerID(nostr_: nostrKey).id)
            defer { FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: noiseKey) }
            switch source {
            case .keyMapping:
                viewModel.registerNostrKeyMapping(nostrKey, for: peer, syncRoutes: false)
            case .favorite:
                FavoritesPersistenceService.shared.addFavorite(
                    peerNoisePublicKey: noiseKey,
                    peerNostrPublicKey: nostrKey,
                    peerNickname: "Alice"
                )
            case .learnedRoute:
                viewModel.nostrPeerRouteStore.upsert(noisePublicKey: noiseKey, nostrPubkey: nostrKey, nickname: "Alice")
            case .verifiedGroupMember:
                let signingKey = TestHelpers.generateRandomData(length: 32)
                let member = GroupMember(fingerprint: noiseKey.sha256Fingerprint(), signingKey: signingKey, nickname: "Alice")
                viewModel.identityManager.upsertCryptographicIdentity(
                    fingerprint: member.fingerprint,
                    noisePublicKey: noiseKey,
                    signingPublicKey: signingKey,
                    claimedNickname: "Alice"
                )
                let group = try #require(viewModel.groupStore.createGroup(named: "crew", creator: member))
                #expect(viewModel.groupStore.recordVerifiedMemberNostrPubkey(
                    groupID: group.groupID,
                    memberFingerprint: member.fingerprint,
                    signingKey: signingKey,
                    nostrPubkeyHex: nostrKey
                ))
                // An account message of this sender is filed under the Noise key.
                #expect(viewModel.hybridAccountDMConversationKey(forNostrPubkey: nostrKey) == PeerID(hexData: noiseKey))
                // The member is found by the Noise key. A short ID does not hold
                // it; here Favorites does, with no Nostr key of its own.
                if !chatHasFullNoiseKey {
                    FavoritesPersistenceService.shared.addFavorite(
                        peerNoisePublicKey: noiseKey,
                        peerNostrPublicKey: nil,
                        peerNickname: "Alice"
                    )
                }
            }

            viewModel.encryptedHistoryStore.setTimer(.hours24, for: peer)
            viewModel.pruneAllExpiredPrivateMessages()
            #expect(harness.removals.latestPastTimerThreads.contains(extensionThread))

            viewModel.setDisappearingTimer(.ephemeral, for: peer)
            #expect(harness.removals.removedThreads.contains(extensionThread))
        }
    }

    /// With previews hidden the push extension leaves an alert in the generic
    /// thread and names no peer in it. The alert still holds the sealed
    /// message, which only the account it was sent to can open.
    @Test("A push alert with hidden previews is removed with the conversation of its sender")
    func redactedPushAlertIsRemovedWithItsConversation() throws {
        let sender = try NostrIdentity.generate()
        let stranger = try NostrIdentity.generate()
        let account = try NostrIdentity.generate()
        let alert = try Self.redactedPushAlert(from: sender, to: account)
        #expect(alert.threadIdentifier == NotificationService.redactedPrivateThreadID)
        #expect(alert.title == NotificationServiceProcessor.fallbackTitle)
        #expect(alert.userInfo["peerID"] == nil)

        let ownThreads: Set<String> = [
            NotificationService.directThreadID(for: PeerID(nostr_: sender.publicKeyHex).id)
        ]
        let otherThreads: Set<String> = [
            NotificationService.directThreadID(for: PeerID(nostr_: stranger.publicKeyHex).id)
        ]
        #expect(Self.clearRemoves(alert, threads: ownThreads, accountKey: account.privateKey))
        #expect(!Self.clearRemoves(alert, threads: otherThreads, accountKey: account.privateKey))
        // Another key cannot open the message, so it cannot tell whose alert this is.
        #expect(!Self.clearRemoves(alert, threads: ownThreads, accountKey: stranger.privateKey))
        #expect(!Self.clearRemoves(alert, threads: ownThreads, accountKey: nil))

        let cutoff = Date()
        let expiries = [NotificationService.DeliveredAlertExpiry(threadIdentifiers: ownThreads, deliveredBefore: cutoff)]
        #expect(Self.timerRemoves(alert, deliveredAt: cutoff.addingTimeInterval(-1), expiries: expiries, accountKey: account.privateKey))
        #expect(!Self.timerRemoves(alert, deliveredAt: cutoff.addingTimeInterval(1), expiries: expiries, accountKey: account.privateKey))
    }

    /// One sender can have a chat in a location channel and an account chat
    /// with the user. They are two conversations. A push alert is always the
    /// account chat's: the gateway and the extension have the account key only.
    @Test("Clearing a location chat or the account chat of one sender leaves the alerts of the other")
    func locationChatAndAccountChatOfOneSenderKeepTheirOwnAlerts() throws {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        let viewModel = harness.viewModel
        let removals = harness.removals
        let sender = try NostrIdentity.generate()
        let me = try NostrIdentity.generate()
        let geohash = "u4pruydq"
        let location = PeerID(nostr_: sender.publicKeyHex, geohash: geohash)
        let account = PeerID(nostr_: sender.publicKeyHex)
        viewModel.registerNostrKeyMapping(sender.publicKeyHex, for: location, syncRoutes: false)
        viewModel.registerGeoDMGeohash(geohash, for: location, syncRoutes: false)
        viewModel.registerNostrKeyMapping(sender.publicKeyHex, for: account, syncRoutes: false)

        // The alerts of the account chat: a push alert with previews hidden,
        // one with previews shown, and one that the app posted itself.
        let hiddenPush = try Self.redactedPushAlert(from: sender, to: me)
        let shownPush = UNMutableNotificationContent()
        shownPush.threadIdentifier = NotificationService.directThreadID(for: account.id)
        let accountLocal = UNMutableNotificationContent()
        accountLocal.threadIdentifier = NotificationService.redactedPrivateThreadID
        accountLocal.userInfo = ["peerID": account.id]
        // A location message never arrives by push, so the app posts its alert.
        let locationLocal = UNMutableNotificationContent()
        locationLocal.threadIdentifier = NotificationService.redactedPrivateThreadID
        locationLocal.userInfo = ["peerID": location.id]

        func removes(_ alert: UNNotificationContent, _ threads: Set<String>) -> Bool {
            Self.clearRemoves(alert, threads: threads, accountKey: me.privateKey)
        }

        let accountCleared = viewModel.notificationThreadIdentifiers(forConversations: [account])
        #expect(removes(hiddenPush, accountCleared))
        #expect(removes(shownPush, accountCleared))
        #expect(removes(accountLocal, accountCleared))
        #expect(!removes(locationLocal, accountCleared))

        // Every way to clear the location chat.
        var locationCleared = [("open", viewModel.notificationThreadIdentifiers(forConversations: [location]))]
        viewModel.encryptedHistoryStore.setTimer(.hours24, for: location)
        viewModel.pruneAllExpiredPrivateMessages()
        locationCleared.append(("timer pass", removals.latestPastTimerThreads))
        removals.threads.removeAll()
        viewModel.setDisappearingTimer(.ephemeral, for: location)
        locationCleared.append(("RAM-only", removals.removedThreads))
        removals.threads.removeAll()
        viewModel.deleteInboxConversation(peerID: location, pinKey: location.id, isGroup: false)
        locationCleared.append(("delete", removals.removedThreads))

        for (clear, threads) in locationCleared {
            #expect(removes(locationLocal, threads), "\(clear)")
            #expect(!removes(hiddenPush, threads), "\(clear)")
            #expect(!removes(shownPush, threads), "\(clear)")
            #expect(!removes(accountLocal, threads), "\(clear)")
        }
    }

    @Test("A post that is taken back leaves a newer alert with the same identifier", arguments: [false, true])
    func postTakenBackLeavesNewerAlert(clearedByPrivacySwitch: Bool) async {
        let thread = NotificationService.directThreadID(for: "aabbccddeeff00aa")
        let center = OneAlertPerIdentifierCenter()
        let generation = NotificationPostGeneration()
        let postsInFlight = NotificationPostsInFlight()

        // The center has taken the older post, and the post still waits for it.
        let olderPostedIn = generation.current
        let olderPost = postsInFlight.begin(Self.catchUpRequest(body: "older", thread: thread).content)
        let olderDelivery = Task {
            await NotificationService.deliver(
                Self.catchUpRequest(body: "older", thread: thread),
                postedIn: olderPostedIn,
                to: center,
                generation: generation,
                post: olderPost,
                postsInFlight: postsInFlight
            )
        }
        await center.firstAddIsHeld()

        if clearedByPrivacySwitch {
            generation.invalidate()
        } else {
            postsInFlight.clear(threadIdentifiers: [thread])
        }
        center.removeDeliveredNotifications(withIdentifiers: [Self.catchUpIdentifier(thread: thread)])

        // A newer message of the same conversation is posted after the clear.
        let newerPost = postsInFlight.begin(Self.catchUpRequest(body: "newer", thread: thread).content)
        await NotificationService.deliver(
            Self.catchUpRequest(body: "newer", thread: thread),
            postedIn: generation.current,
            to: center,
            generation: generation,
            post: newerPost,
            postsInFlight: postsInFlight
        )

        center.releaseFirstAdd()
        await olderDelivery.value

        #expect(center.deliveredBody(for: Self.catchUpIdentifier(thread: thread)) == "newer")
    }

    /// Catch-up posts of one conversation share a request identifier.
    private nonisolated static func catchUpIdentifier(thread: String) -> String {
        "private-catchup-\(thread)"
    }

    private nonisolated static func catchUpRequest(body: String, thread: String) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.body = body
        content.threadIdentifier = thread
        return UNNotificationRequest(identifier: catchUpIdentifier(thread: thread), content: content, trigger: nil)
    }

    /// The alert that the push extension leaves for a message from `sender`
    /// when previews are hidden.
    private static func redactedPushAlert(
        from sender: NostrIdentity,
        to account: NostrIdentity
    ) throws -> UNNotificationContent {
        let giftWrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "text",
            recipientPubkey: account.publicKeyHex,
            senderIdentity: sender
        )
        let suiteName = "delivered-alerts-push-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: NotificationServiceProcessor.hidePreviewsKey)
        let content = UNMutableNotificationContent()
        content.userInfo = [
            "event_id": giftWrap.id,
            "gw": ["p": giftWrap.pubkey, "c": giftWrap.content]
        ]
        let decrypted = NotificationServiceProcessor.process(
            content: content,
            sharedDefaults: defaults,
            recipientPrivateKey: account.privateKey
        )
        #expect(decrypted?.senderPubkeyHex == sender.publicKeyHex)
        return content
    }

    /// Whether a clear of `threads` removes the delivered `alert`.
    private static func clearRemoves(_ alert: UNNotificationContent, threads: Set<String>, accountKey: Data?) -> Bool {
        NotificationService.matchesClearedThreads(
            content: alert,
            threadIdentifiers: threads,
            pushSenderThread: NotificationService.pushSenderThread(of: alert, recipientPrivateKey: accountKey)
        )
    }

    /// Whether a timer pass removes the delivered `alert`.
    private static func timerRemoves(
        _ alert: UNNotificationContent,
        deliveredAt: Date,
        expiries: [NotificationService.DeliveredAlertExpiry],
        accountKey: Data?
    ) -> Bool {
        NotificationService.isPastTimer(
            content: alert,
            deliveredAt: deliveredAt,
            expiries: expiries,
            pushSenderThread: NotificationService.pushSenderThread(of: alert, recipientPrivateKey: accountKey)
        )
    }

    /// A notification center that keeps one delivered alert per request
    /// identifier, as the system does, and holds the first `add` open after it
    /// has taken the request.
    private final class OneAlertPerIdentifierCenter: NotificationCenterPosting, @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [String: String] = [:]
        private var holdsNextAdd = true
        private var isHolding = false
        private var holdWaiter: CheckedContinuation<Void, Never>?
        private var heldAdd: CheckedContinuation<Void, Never>?

        func deliveredBody(for identifier: String) -> String? {
            lock.withLock { bodies[identifier] }
        }

        /// Returns when the center has taken the first request and holds its `add` open.
        func firstAddIsHeld() async {
            await withCheckedContinuation { continuation in
                let alreadyHolding = lock.withLock { () -> Bool in
                    if isHolding { return true }
                    holdWaiter = continuation
                    return false
                }
                if alreadyHolding { continuation.resume() }
            }
        }

        func releaseFirstAdd() {
            let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                defer { heldAdd = nil }
                return heldAdd
            }
            continuation?.resume()
        }

        func add(_ request: UNNotificationRequest) async throws {
            let holds = lock.withLock { () -> Bool in
                bodies[request.identifier] = request.content.body
                defer { holdsNextAdd = false }
                return holdsNextAdd
            }
            guard holds else { return }
            await withCheckedContinuation { continuation in
                let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                    heldAdd = continuation
                    isHolding = true
                    defer { holdWaiter = nil }
                    return holdWaiter
                }
                waiter?.resume()
            }
        }

        func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
            lock.withLock {
                for identifier in identifiers {
                    bodies[identifier] = nil
                }
            }
        }

        func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {}
    }

    private func makeIsolatedNetworkActivation(storage: UserDefaults) -> NetworkActivationService {
        final class NoopReachability: NetworkReachabilityMonitoring {
            var isReachable: Bool { true }
            var reachabilityPublisher: AnyPublisher<Bool, Never> { Empty().eraseToAnyPublisher() }
            var pathDidChangePublisher: AnyPublisher<Void, Never> { Empty().eraseToAnyPublisher() }
            func start() {}
            func stop() {}
        }
        final class NoopTor: NetworkActivationTorControlling {
            func setAutoStartAllowed(_ allowed: Bool) {}
            func startIfNeeded() {}
            func shutdownCompletely() {}
        }
        final class NoopRelays: NetworkActivationRelayControlling {
            func connect() {}
            func disconnect() {}
            func resetForPanicWipe() {}
            func resetForNetworkRecovery() {}
            func recoverFailedRelays() {}
        }
        final class NoopProxy: NetworkActivationProxyControlling {
            func setProxyMode(useTor: Bool) {}
            func rebuild() {}
        }
        return NetworkActivationService(
            storage: storage,
            locationPermissionPublisher: Empty().eraseToAnyPublisher(),
            mutualFavoritesPublisher: Empty().eraseToAnyPublisher(),
            permissionProvider: { .authorized },
            mutualFavoritesProvider: { [] },
            reachabilityMonitor: NoopReachability(),
            torController: NoopTor(),
            relayController: NoopRelays(),
            proxyController: NoopProxy(),
            notificationCenter: NotificationCenter()
        )
    }
}
