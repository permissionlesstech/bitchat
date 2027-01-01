//
// ChatViewModelEncryptedHistoryTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import CryptoKit
import Foundation
import Observation
import os
import Testing
import UserNotifications
@testable import bitchat

@Suite("ChatViewModel Encrypted History & Inbox Management Tests")
@MainActor
struct ChatViewModelEncryptedHistoryTests {

    private func makeViewModel(
        keychain: MockKeychain = MockKeychain(),
        historyURL: URL? = nil,
        readReceiptsDefaults: UserDefaults? = nil,
        encryptedHistoryStore: EncryptedHistoryStore? = nil,
        identityManager: (any SecureIdentityStateManagerProtocol)? = nil,
        nostrTransport: NostrTransport? = nil,
        nostrActivationAllowed: @escaping @MainActor () -> Bool = { true },
        notificationService: NotificationService = .shared
    ) -> (ChatViewModel, MockKeychain, URL, UserDefaults, String) {
        let suiteName = "cvm-hist-\(UUID().uuidString)"
        let defaults = readReceiptsDefaults ?? UserDefaults(suiteName: suiteName)!
        let url = historyURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("cvm-hist-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("history.enc")
        let resolvedIdentityManager = identityManager ?? MockIdentityManager(keychain)
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let transport = MockTransport()
        let historyStore = encryptedHistoryStore ?? EncryptedHistoryStore(
            keychain: keychain,
            fileURL: url,
            persistenceEnabledProvider: { true }
        )
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: resolvedIdentityManager,
            transport: transport,
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            readReceiptsDefaults: defaults,
            encryptedHistoryStore: historyStore,
            nostrTransport: nostrTransport,
            nostrActivationAllowed: nostrActivationAllowed,
            notificationService: notificationService
        )
        return (vm, keychain, url, defaults, suiteName)
    }

    private func makeRemoteDescriptor(filename: String) throws -> (EncryptedRemoteMediaDescriptor, Data) {
        let plaintext = TestImageFixtures.makeJPEG(width: 2, height: 2, comment: Data(UUID().uuidString.utf8))
        let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)
        let descriptor = EncryptedRemoteMediaDescriptor(
            v: EncryptedRemoteMediaDescriptor.currentVersion,
            u: "https://blossom.example.com/\(sealed.cipherSha256Hex)",
            k: Base64URLCoding.encode(sealed.keyData),
            h: sealed.cipherSha256Hex,
            p: sealed.plainSha256Hex,
            m: "image/jpeg",
            n: filename,
            s: plaintext.count
        )
        return (descriptor, plaintext)
    }

    @Test("Disappearing timer prunes expired messages on set, sweep, and incoming change while keeping fresh ones")
    func disappearingTimerPruningPaths() {
        let (vm, _, url, defaults, suiteName) = makeViewModel()
        defer {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            defaults.removePersistentDomain(forName: suiteName)
        }

        let peer = PeerID(str: "0011223344556677")
        let convID = ConversationID.directPeer(peer)
        let now = Date()
        let oldMsg = BitchatMessage(
            id: "old-1",
            sender: "Alice",
            content: "expired",
            timestamp: now.addingTimeInterval(-(25 * 3_600)),
            isRelay: false,
            isPrivate: true,
            senderPeerID: peer
        )
        let freshMsg = BitchatMessage(
            id: "fresh-1",
            sender: "Alice",
            content: "fresh",
            timestamp: now.addingTimeInterval(-30),
            isRelay: false,
            isPrivate: true,
            senderPeerID: peer
        )
        _ = vm.conversations.append(oldMsg, to: convID)
        _ = vm.conversations.append(freshMsg, to: convID)

        vm.setDisappearingTimer(.hours24, for: peer)
        #expect(vm.disappearingTimer(for: peer) == .hours24)
        #expect(vm.conversations.conversationsByID[convID]?.messages.map(\.id) == ["fresh-1"])

        // Incoming direct change with another expired message triggers pruneExpiredIfIncomingDirectChange.
        let lateOld = BitchatMessage(
            id: "old-2",
            sender: "Alice",
            content: "late expired",
            timestamp: now.addingTimeInterval(-(30 * 3_600)),
            isRelay: false,
            isPrivate: true,
            senderPeerID: peer
        )
        _ = vm.conversations.append(lateOld, to: convID)
        vm.pruneExpiredIfIncomingDirectChange(.appended(convID, lateOld), now: now)
        #expect(vm.conversations.conversationsByID[convID]?.messages.map(\.id) == ["fresh-1"])

        // Advancing time past 24 hours prunes fresh-1 during full sweep.
        vm.pruneAllExpiredPrivateMessages(now: now.addingTimeInterval(25 * 3_600))
        #expect(vm.conversations.conversationsByID[convID]?.messages.isEmpty == true)
    }

    @Test("Mesh disconnect preserves the open DM's disappearing timer, selection and message authors")
    func meshDisconnectMigratesPrivateConversation() {
        let (vm, _, url, defaults, suiteName) = makeViewModel()
        defer {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            defaults.removePersistentDomain(forName: suiteName)
        }
        let stable = PeerID(hexData: Data(repeating: 0x63, count: 32))
        let short = stable.toShort()
        vm.cacheStablePeerID(stable, for: short)
        vm.selectedPrivateChatPeer = short
        vm.setDisappearingTimer(.hours24, for: short)
        let systemRow = BitchatMessage(
            sender: "system", content: "local notice", timestamp: Date(), isRelay: false, isPrivate: true
        )
        vm.appendPrivateMessage(systemRow, to: short)
        #expect(vm.conversations.selectedPrivatePeerID == short)
        let selectionChanges = ObservationCounter()
        @MainActor
        final class SelectionTracker {
            let store: ConversationStore
            let counter: ObservationCounter
            var active = true

            init(store: ConversationStore, counter: ObservationCounter) {
                self.store = store
                self.counter = counter
            }

            func arm() {
                withObservationTracking {
                    _ = store.selectedPrivatePeerID
                } onChange: { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.active else { return }
                        self.counter.increment()
                        self.arm()
                    }
                }
            }
        }
        let tracker = SelectionTracker(store: vm.conversations, counter: selectionChanges)
        tracker.arm()
        defer { tracker.active = false }

        vm.didReceiveTransportEvent(.peerDisconnected(short))

        // Selection hands off directly from `short` to `stable` in a single write (no nil flicker).
        #expect(selectionChanges.value == 1)
        #expect(vm.conversations.selectedPrivatePeerID == stable)
        #expect(vm.disappearingTimer(for: stable) == .hours24)
        #expect(vm.disappearingTimer(for: short) == .hours24)
        #expect(vm.encryptedHistoryStore.timer(for: stable) == .hours24)
        #expect(vm.encryptedHistoryStore.timer(for: short) == .off)
        #expect(vm.privateMessages(for: stable).contains { $0.id == systemRow.id && $0.senderPeerID == nil })
        #expect(vm.conversations.conversationsByID[.directPeer(short)] == nil)
    }

    @Test("Conversation mute uses canonical key and clears legacy raw-ID mute aliases on unmute")
    func conversationMuteAndLegacyAliasCleanup() {
        let (vm, _, url, defaults, suiteName) = makeViewModel()
        defer {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            defaults.removePersistentDomain(forName: suiteName)
        }

        let noiseKey = Data((1...32).map(UInt8.init))
        let fullPeer = PeerID(hexData: noiseKey)
        let canonical = vm.canonicalMuteKey(for: fullPeer)
        #expect(canonical == noiseKey.sha256Fingerprint())

        // Simulate a legacy raw-ID mute entry.
        InboxMutedChats.toggle(fullPeer.id, in: defaults)
        #expect(vm.isConversationMuted(for: fullPeer, in: defaults))

        // Toggling mute must detect the legacy entry and clear both raw + canonical keys.
        let nowMuted = vm.toggleConversationMute(for: fullPeer, in: defaults)
        #expect(!nowMuted)
        #expect(!vm.isConversationMuted(for: fullPeer, in: defaults))

        // Toggling again mutes under the canonical fingerprint key.
        #expect(vm.toggleConversationMute(for: fullPeer, in: defaults))
        #expect(vm.isConversationMuted(for: fullPeer, in: defaults))
        #expect(InboxMutedChats.mutedKeys(in: defaults).contains(canonical))
    }

    @Test("setInboxConversationUnread and deleteInboxConversation update unread state, timers, and tombstones")
    func inboxUnreadToggleAndDeleteConversation() {
        let (vm, _, url, defaults, suiteName) = makeViewModel()
        defer {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            defaults.removePersistentDomain(forName: suiteName)
        }

        let peer = PeerID(str: "aabbccddeeff0011")
        let convID = ConversationID.directPeer(peer)
        let msg = BitchatMessage(
            id: "del-msg-1",
            sender: "Bob",
            content: "secret",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            senderPeerID: peer
        )
        _ = vm.conversations.append(msg, to: convID)
        vm.setDisappearingTimer(.hours24, for: peer)

        vm.setInboxConversationUnread(true, for: peer, pinKey: peer.id)
        #expect(vm.conversations.unreadConversations.contains(convID))
        vm.setInboxConversationUnread(false, for: peer, pinKey: peer.id)
        #expect(!vm.conversations.unreadConversations.contains(convID))

        vm.selectedPrivateChatPeer = peer
        vm.deleteInboxConversation(peerID: peer, pinKey: peer.id, isGroup: false)

        #expect(vm.selectedPrivateChatPeer == nil)
        #expect(vm.conversations.conversationsByID[convID] == nil)
        #expect(vm.disappearingTimer(for: peer) == .off)
    }

    @Test("A deleted route contact stays deleted when the peer sends its Nostr route again")
    func deletedRouteContactDoesNotReturnAfterRouteExchange() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let (vm, _, url, defaults, suiteName) = makeViewModel()
            let noiseKey = TestHelpers.generateRandomData(length: 32)
            let signingKey = TestHelpers.generateRandomData(length: 32)
            let fingerprint = noiseKey.sha256Fingerprint()
            let stablePeerID = PeerID(hexData: noiseKey)
            let remoteNostr = try NostrIdentity.generate()
            defer {
                vm.nostrPeerRouteStore.removeRoute(forFingerprint: fingerprint)
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                defaults.removePersistentDomain(forName: suiteName)
            }

            // The peer's signed route bundle. The peer sends it on each new
            // Noise session while it still has the chat.
            let signed = try #require(FriendInvite.makeSigned(
                nickname: "Alice",
                noisePublicKey: noiseKey,
                signingPublicKey: signingKey,
                nostrIdentity: remoteNostr
            ))
            let payload = try #require(signed.favoriteAcceptancePayload().data(using: .utf8))

            // We sent a DM to the peer, so the first route exchange is accepted.
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "route-return-1",
                    sender: vm.nickname,
                    content: "hello",
                    timestamp: Date().addingTimeInterval(-30),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: "Alice",
                    senderPeerID: vm.meshService.myPeerID
                ),
                to: .directPeer(stablePeerID)
            )
            vm.privateConversationCoordinator.handleNostrRouteExchangePayload(from: stablePeerID, payload: payload)
            #expect(vm.nostrPeerRouteStore.route(forFingerprint: fingerprint) != nil)

            let model = PeerListModel(chatViewModel: vm, conversations: vm.conversations)
            let row = try #require(model.inboxRows.first(where: { $0.pinKey == fingerprint }))
            model.deleteInboxChat(row)
            #expect(vm.nostrPeerRouteStore.route(forFingerprint: fingerprint) == nil)

            // After the delete we have no sent DM and no favorite. The same
            // bundle must not store the route again.
            vm.privateConversationCoordinator.handleNostrRouteExchangePayload(from: stablePeerID, payload: payload)

            #expect(vm.nostrPeerRouteStore.route(forFingerprint: fingerprint) == nil)
            let freshModel = PeerListModel(chatViewModel: vm, conversations: vm.conversations)
            #expect(!freshModel.inboxRows.contains(where: { $0.pinKey == fingerprint }))
        }
    }

    @Test("deleteInboxConversation removes learned Nostr route, favorite, alias conversations, and records replay tombstones")
    func deleteInboxConversationRemovesLearnedNostrRouteAndAliases() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let (vm, _, url, defaults, suiteName) = makeViewModel()
            let noiseKey = TestHelpers.generateRandomData(length: 32)
            let fingerprint = noiseKey.sha256Fingerprint()
            let stablePeerID = PeerID(hexData: noiseKey)
            let shortPeerID = PeerID(publicKey: noiseKey)
            let remoteNostr = try NostrIdentity.generate()
            let accountPeerID = PeerID(nostr_: remoteNostr.publicKeyHex)
            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: noiseKey)
                InboxPinnedChats.unpin(fingerprint)
                InboxMutedChats.unmute(fingerprint)
                InboxMutedChats.unmute(stablePeerID.id)
                InboxMutedChats.unmute(shortPeerID.id)
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                defaults.removePersistentDomain(forName: suiteName)
            }

            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: remoteNostr.npub,
                peerNickname: "Alice"
            )
            vm.nostrPeerRouteStore.upsert(
                noisePublicKey: noiseKey,
                nostrPubkey: remoteNostr.publicKeyHex,
                nickname: "Alice"
            )
            vm.registerNostrKeyMapping(remoteNostr.publicKeyHex, for: stablePeerID)
            vm.registerNostrKeyMapping(remoteNostr.publicKeyHex, for: accountPeerID)

            let now = Date()
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "route-del-1",
                    sender: "Alice",
                    content: "ble message",
                    timestamp: now.addingTimeInterval(-30),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: shortPeerID
                ),
                to: .directPeer(shortPeerID)
            )
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "route-del-2",
                    sender: "Alice",
                    content: "nostr message",
                    timestamp: now.addingTimeInterval(-10),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: stablePeerID
                ),
                to: .directPeer(stablePeerID)
            )
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "route-del-3",
                    sender: "Alice",
                    content: "account nip17 message",
                    timestamp: now.addingTimeInterval(-5),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: accountPeerID
                ),
                to: .directPeer(accountPeerID)
            )

            let model = PeerListModel(chatViewModel: vm, conversations: vm.conversations)
            let row = try #require(model.inboxRows.first(where: { $0.pinKey == fingerprint }))

            model.deleteInboxChat(row)

            #expect(!model.inboxRows.contains(where: { $0.pinKey == fingerprint }))
            #expect(vm.nostrPeerRouteStore.route(forFingerprint: fingerprint) == nil)
            #expect(FavoritesPersistenceService.shared.isFavorite(noiseKey) == false)
            #expect(vm.conversations.conversationsByID[.directPeer(shortPeerID)] == nil)
            #expect(vm.conversations.conversationsByID[.directPeer(stablePeerID)] == nil)
            #expect(vm.conversations.conversationsByID[.directPeer(accountPeerID)] == nil)
            #expect(vm.nostrKeyMapping[stablePeerID] == nil)
            #expect(vm.nostrKeyMapping[accountPeerID] == nil)

            // Replayed messages from any alias or the peer's Nostr pubkey are suppressed by tombstones.
            let replayTimestamp = now.addingTimeInterval(-60)
            #expect(vm.encryptedHistoryStore.isDeletedPrivateMessage(
                messageID: "unseen-replay-id",
                peerID: accountPeerID,
                senderPubkey: remoteNostr.publicKeyHex,
                timestamp: replayTimestamp
            ))
            #expect(vm.encryptedHistoryStore.isDeletedPrivateMessage(
                messageID: "unseen-replay-id-2",
                peerID: stablePeerID,
                senderPubkey: nil,
                timestamp: replayTimestamp
            ))
            #expect(vm.encryptedHistoryStore.isDeletedPrivateMessage(
                messageID: "unseen-replay-id-3",
                peerID: shortPeerID,
                senderPubkey: nil,
                timestamp: replayTimestamp
            ))
        }
    }

    @Test("ingestPushDecryptedStandardNIP17Message registers interop mode, inserts DM, and marks conversation read")
    func ingestPushDecryptedStandardNIP17Message() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (vm, _, url, defaults, suiteName) = makeViewModel()
            defer {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                defaults.removePersistentDomain(forName: suiteName)
            }

            let sender = try NostrIdentity.generate()
            let peerID = PeerID(nostr_: sender.publicKeyHex)
            vm.ingestPushDecryptedStandardNIP17Message(
                messageID: "push-nip17-1",
                content: "hello from push",
                senderPubkeyHex: sender.publicKeyHex.uppercased(),
                peerID: peerID,
                recipientPubkeyHex: String(repeating: "ab", count: 32),
                timestamp: Date()
            )

            #expect(NostrPeerInteropStore.shared.mode(forPubkeyHex: sender.publicKeyHex) == .standardNIP17Plaintext)
            #expect(vm.nostrKeyMapping[peerID] == sender.publicKeyHex)
            let msgs = vm.conversations.conversationsByID[.directPeer(peerID)]?.messages ?? []
            #expect(msgs.contains { $0.id == "push-nip17-1" && $0.content == "hello from push" })
            #expect(!vm.conversations.unreadConversations.contains(.directPeer(peerID)))
        }
    }

    @Test("Persisted history restore and clearPersistedPrivateHistory round-trip direct messages and metadata")
    func restoreAndClearPersistedPrivateHistory() async throws {
        let keychain = MockKeychain()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cvm-restore-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("history.enc")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let sender = try NostrIdentity.generate()
        let peer = PeerID(nostr_: sender.publicKeyHex, geohash: "u4pru")
        let convID = ConversationID.directPeer(peer)

        let (vm1, _, _, d1, s1) = makeViewModel(keychain: keychain, historyURL: url)
        defer { d1.removePersistentDomain(forName: s1) }
        vm1.registerGeoDMGeohash("u4pru", for: peer)
        vm1.registerNostrKeyMapping(sender.publicKeyHex, for: peer)
        _ = vm1.conversations.append(
            BitchatMessage(id: "persist-0", sender: "Alice", content: "earlier read", timestamp: Date().addingTimeInterval(-10), isRelay: false, isPrivate: true, senderPeerID: peer),
            to: convID
        )
        _ = vm1.conversations.append(
            BitchatMessage(id: "persist-1", sender: "Alice", content: "remember me", timestamp: Date(), isRelay: false, isPrivate: true, senderPeerID: peer),
            to: convID
        )
        vm1.conversations.markUnread(convID, firstUnreadMessageID: "persist-1")
        vm1.flushPersistedPrivateHistorySynchronously()
        #expect(FileManager.default.fileExists(atPath: url.path))

        let (vm2, _, _, d2, s2) = makeViewModel(keychain: keychain, historyURL: url)
        defer { d2.removePersistentDomain(forName: s2) }
        #expect(await TestHelpers.waitUntil(
            { vm2.conversations.conversationsByID[convID]?.messages.map(\.id) == ["persist-0", "persist-1"] },
            timeout: TestConstants.settleTimeout
        ))
        #expect(vm2.conversations.unreadConversations.contains(convID))
        #expect(vm2.conversations.conversationsByID[convID]?.firstUnreadMessageID == "persist-1")
        #expect(vm2.geoDMGeohashByPeerID[peer] == "u4pru")
        #expect(vm2.nostrKeyMapping[peer] == sender.publicKeyHex)

        // clearPersistedPrivateHistory wipes disk file and read receipts defaults.
        d2.set(["r1"], forKey: "sentReadReceipts")
        await SharedStateTestGate.shared.withExclusiveAccess {
            vm2.clearPersistedPrivateHistory()
        }
        #expect(d2.object(forKey: "sentReadReceipts") == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("A stored location thread on the shared nostr_ key moves to its geohash key at load")
    func restoreMovesALegacyLocationThreadOffTheAccountKey() async throws {
        let keychain = MockKeychain()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cvm-legacy-geodm-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("history.enc")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let locationPeer = try NostrIdentity.generate()
        let accountPeer = try NostrIdentity.generate()
        let legacyLocation = PeerID(nostr_: locationPeer.publicKeyHex)
        let accountThread = PeerID(nostr_: accountPeer.publicKeyHex)
        let movedLocation = PeerID(nostr_: locationPeer.publicKeyHex, geohash: "u4pru")

        // Older builds kept the location thread on the bare `nostr_` key.
        let (vm1, _, _, d1, s1) = makeViewModel(keychain: keychain, historyURL: url)
        defer { d1.removePersistentDomain(forName: s1) }
        vm1.registerGeoDMGeohash("u4pru", for: legacyLocation)
        vm1.registerNostrKeyMapping(locationPeer.publicKeyHex, for: legacyLocation)
        vm1.registerNostrKeyMapping(accountPeer.publicKeyHex, for: accountThread)
        let now = Date()
        _ = vm1.conversations.append(
            BitchatMessage(id: "geo-in", sender: "alice", content: "hi", timestamp: now.addingTimeInterval(-2), isRelay: false, isPrivate: true, senderPeerID: legacyLocation),
            to: .directPeer(legacyLocation)
        )
        _ = vm1.conversations.append(
            BitchatMessage(id: "geo-out", sender: vm1.nickname, content: "hey", timestamp: now.addingTimeInterval(-1), isRelay: false, isPrivate: true, senderPeerID: vm1.myPeerID),
            to: .directPeer(legacyLocation)
        )
        _ = vm1.conversations.append(
            BitchatMessage(id: "account-in", sender: "bob", content: "yo", timestamp: now, isRelay: false, isPrivate: true, senderPeerID: accountThread),
            to: .directPeer(accountThread)
        )
        vm1.conversations.markUnread(.directPeer(legacyLocation))
        #expect(await TestHelpers.waitUntil({
            vm1.flushPersistedPrivateHistorySynchronously()
            return FileManager.default.fileExists(atPath: url.path)
        }, timeout: TestConstants.settleTimeout))

        let (vm2, _, _, d2, s2) = makeViewModel(keychain: keychain, historyURL: url)
        defer { d2.removePersistentDomain(forName: s2) }
        #expect(await TestHelpers.waitUntil(
            { vm2.conversations.conversationsByID[.directPeer(movedLocation)]?.messages.count == 2 },
            timeout: TestConstants.settleTimeout
        ))
        let moved = vm2.conversations.conversationsByID[.directPeer(movedLocation)]?.messages ?? []
        #expect(moved.map(\.id) == ["geo-in", "geo-out"])
        // Incoming rows follow the thread key; my own rows keep my sender ID.
        #expect(moved.map(\.senderPeerID) == [movedLocation, vm1.myPeerID])
        #expect(vm2.conversations.unreadConversations.contains(.directPeer(movedLocation)))
        #expect(vm2.geoDMGeohashByPeerID[movedLocation] == "u4pru")
        #expect(vm2.nostrKeyMapping[movedLocation] == locationPeer.publicKeyHex)
        #expect(vm2.geoDMGeohashByPeerID[legacyLocation] == nil)
        #expect(vm2.nostrKeyMapping[legacyLocation] == nil)
        #expect(vm2.conversations.conversationsByID[.directPeer(legacyLocation)]?.messages.isEmpty ?? true)
        // The account thread keeps its key and gets no geohash.
        #expect(vm2.conversations.conversationsByID[.directPeer(accountThread)]?.messages.map(\.id) == ["account-in"])
        #expect(vm2.geoDMGeohashByPeerID[accountThread] == nil)
    }

    @Test("Thread read records survive a save and restore, and only for a thread that is saved")
    func threadReadRecordsRoundTripPerThread() async throws {
        let keychain = MockKeychain()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cvm-read-thread-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("history.enc")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let locationPubkey = String(repeating: "a1", count: 32)
        let locationPeer = PeerID(nostr_: locationPubkey, geohash: "u4pru")
        let otherThread = PeerID(nostr_: String(repeating: "b2", count: 32))
        let (vm1, _, _, d1, s1) = makeViewModel(keychain: keychain, historyURL: url)
        defer { d1.removePersistentDomain(forName: s1) }
        vm1.registerGeoDMGeohash("u4pru", for: locationPeer)
        vm1.registerNostrKeyMapping(locationPubkey, for: locationPeer)
        for id in ["read-1", "held-1"] {
            _ = vm1.conversations.append(
                BitchatMessage(id: id, sender: "alice", content: id, timestamp: Date(),
                               isRelay: false, isPrivate: true, senderPeerID: locationPeer),
                to: .directPeer(locationPeer)
            )
        }
        vm1.markReadReceiptSent("read-1", in: locationPeer)
        vm1.markReadReceiptWithheld("held-1", in: locationPeer)
        // A record of a thread that is not saved must not reach the disk,
        // even though another saved thread holds the same message ID. A plain
        // record of an ID that only a `nostr_` thread holds stays off it too.
        vm1.markReadReceiptSent("read-1", in: otherThread)
        vm1.markReadReceiptSent("read-1")
        #expect(await TestHelpers.waitUntil({
            vm1.flushPersistedPrivateHistorySynchronously()
            return FileManager.default.fileExists(atPath: url.path)
        }, timeout: TestConstants.settleTimeout))

        let (vm2, _, _, d2, s2) = makeViewModel(keychain: keychain, historyURL: url)
        defer { d2.removePersistentDomain(forName: s2) }
        #expect(await TestHelpers.waitUntil(
            { vm2.conversations.conversationsByID[.directPeer(locationPeer)]?.messages.count == 2 },
            timeout: TestConstants.settleTimeout
        ))
        #expect(vm2.scopedReadReceipts == [
            ScopedReadReceipt(threadID: locationPeer.id, messageID: "read-1"),
            ScopedReadReceipt(threadID: locationPeer.id, messageID: "held-1")
        ])
        #expect(vm2.scopedWithheldReadReceipts == [ScopedReadReceipt(threadID: locationPeer.id, messageID: "held-1")])
        #expect(vm2.sentReadReceipts.isEmpty)
        #expect(!vm2.hasHandledRead("read-1", in: otherThread))
    }

    /// A snapshot from before `nostr_` threads had their own read records
    /// keeps every read in the plain set. Decoding moves a plain record into
    /// the `nostr_` threads that hold its message, but only when no mesh or
    /// Noise-key thread holds it too. A snapshot written now keeps its
    /// records as they are, so the move never runs twice.
    @Test("Decoding an older snapshot moves plain reads of nostr_ threads into those threads once")
    func decodingOlderSnapshotMovesPlainReadsIntoNostrThreads() throws {
        let locationPeer = PeerID(nostr_: String(repeating: "a1", count: 32))
        let meshPeer = PeerID(str: "0011223344556677")
        func message(_ id: String, from peer: PeerID) -> BitchatMessage {
            BitchatMessage(id: id, sender: "alice", content: id, timestamp: Date(timeIntervalSince1970: 1_000),
                           isRelay: false, isPrivate: true, senderPeerID: peer)
        }
        let snapshot = EncryptedHistoryStore.Snapshot(
            messagesByPeerID: [
                locationPeer.id: ["geo-read", "geo-held", "shared-read"].map { message($0, from: locationPeer) },
                meshPeer.id: [message("shared-read", from: meshPeer), message("mesh-read", from: meshPeer)]
            ],
            sentReadReceipts: ["geo-held", "geo-read", "mesh-read", "shared-read"],
            withheldReadReceipts: ["geo-held"]
        )
        let encoded = try JSONEncoder().encode(snapshot)
        var json = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        json.removeValue(forKey: "scopedReadReceipts")
        json.removeValue(forKey: "scopedWithheldReadReceipts")
        let olderData = try JSONSerialization.data(withJSONObject: json)

        let decoded = try JSONDecoder().decode(EncryptedHistoryStore.Snapshot.self, from: olderData)
        #expect(Set(decoded.scopedReadReceipts) == [
            ScopedReadReceipt(threadID: locationPeer.id, messageID: "geo-read"),
            ScopedReadReceipt(threadID: locationPeer.id, messageID: "geo-held")
        ])
        #expect(decoded.scopedWithheldReadReceipts == [ScopedReadReceipt(threadID: locationPeer.id, messageID: "geo-held")])
        // A mesh thread also holds "shared-read", so it may be the one that was read.
        #expect(Set(decoded.sentReadReceipts) == ["mesh-read", "shared-read"])
        #expect(decoded.withheldReadReceipts.isEmpty)

        // The current format keeps plain records as they are.
        let current = try JSONDecoder().decode(EncryptedHistoryStore.Snapshot.self, from: encoded)
        #expect(current.sentReadReceipts == snapshot.sentReadReceipts)
        #expect(current.withheldReadReceipts == ["geo-held"])
        #expect(current.scopedReadReceipts.isEmpty)
    }

    @Test("Deleting one nostr_ chat hides only that thread's copy of a message ID")
    func deletingOneNostrChatKeepsOtherThreadsCopy() async throws {
        let (vm, _, url, defaults, suiteName) = makeViewModel()
        defer {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            defaults.removePersistentDomain(forName: suiteName)
        }
        let pubkey = String(repeating: "a1", count: 32)
        let location = PeerID(nostr_: pubkey, geohash: "u4pru")
        let account = PeerID(nostr_: pubkey)
        vm.registerGeoDMGeohash("u4pru", for: location)
        vm.registerNostrKeyMapping(pubkey, for: location)
        vm.registerNostrKeyMapping(pubkey, for: account)
        let mesh = PeerID(str: "0011223344556677")
        for peer in [location, account, mesh] {
            _ = vm.conversations.append(
                BitchatMessage(id: "same-id", sender: "alice", content: "hi", timestamp: Date(),
                               isRelay: false, isPrivate: true, senderPeerID: peer),
                to: .directPeer(peer)
            )
        }

        let beforeDelete = Date().addingTimeInterval(-1)
        vm.deleteInboxConversation(peerID: location, pinKey: location.id, isGroup: false)
        #expect(vm.conversations.conversationsByID[.directPeer(location)] == nil)
        #expect(vm.conversations.conversationsByID[.directPeer(account)]?.messages.map(\.id) == ["same-id"])
        #expect(vm.nostrKeyMapping[account] == pubkey)
        #expect(vm.isDeletedPrivateMessage(messageID: "unseen-old", peerID: location, senderPubkey: pubkey, timestamp: beforeDelete))
        #expect(!vm.isDeletedPrivateMessage(messageID: "unseen-old", peerID: account, senderPubkey: pubkey, timestamp: beforeDelete))

        // A copy that arrives after the delete time passes the time cutoffs,
        // so only the per-message tombstones decide.
        let later = Date().addingTimeInterval(3_600)
        #expect(vm.isDeletedPrivateMessage(messageID: "same-id", peerID: location, senderPubkey: nil, timestamp: later))
        #expect(!vm.isDeletedPrivateMessage(messageID: "same-id", peerID: account, senderPubkey: nil, timestamp: later))
        #expect(!vm.isDeletedPrivateMessage(messageID: "same-id", peerID: mesh, senderPubkey: nil, timestamp: later))
        #expect(vm.conversations.conversationsByID[.directPeer(account)]?.containsMessage(withID: "same-id") == true)
    }

    @Test("Thread tombstones block only their own thread, also after a restart")
    func threadTombstonesBlockOnlyTheirOwnThread() throws {
        let keychain = MockKeychain()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tombstone-thread-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("history.enc")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let location = PeerID(nostr_: String(repeating: "a1", count: 32))
        let account = PeerID(nostr_: String(repeating: "c3", count: 32))
        let mesh = PeerID(str: "0011223344556677")
        let deletedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let later = deletedAt.addingTimeInterval(60)
        func expectScopedTombstones(_ store: EncryptedHistoryStore) {
            #expect(store.isDeletedPrivateMessage(messageID: "same-id", peerID: location, senderPubkey: nil, timestamp: later))
            #expect(!store.isDeletedPrivateMessage(messageID: "same-id", peerID: account, senderPubkey: nil, timestamp: later))
            #expect(!store.isDeletedPrivateMessage(messageID: "same-id", peerID: mesh, senderPubkey: nil, timestamp: later))
            // A plain tombstone of a mesh thread does not reach a `nostr_` thread.
            #expect(store.isDeletedPrivateMessage(messageID: "mesh-gone", peerID: mesh, senderPubkey: nil, timestamp: later))
            #expect(!store.isDeletedPrivateMessage(messageID: "mesh-gone", peerID: account, senderPubkey: nil, timestamp: later))
        }

        let store1 = EncryptedHistoryStore(keychain: keychain, fileURL: url, persistenceEnabledProvider: { true })
        store1.recordDeletedPrivateMessages(
            messageIDs: ["mesh-gone"],
            threadMessages: [.init(threadID: location.id, messageID: "same-id")],
            keys: [location.id],
            deletedAt: deletedAt
        )
        expectScopedTombstones(store1)
        store1.save(from: ConversationStore(), nostrKeyMapping: [:], now: deletedAt, synchronous: true)

        let store2 = EncryptedHistoryStore(keychain: keychain, fileURL: url, persistenceEnabledProvider: { true })
        #expect(store2.load(now: later) != nil)
        expectScopedTombstones(store2)
    }

    @Test("changeAffectsDirectConversation filters partial delivery and non-direct events")
    func changeAffectsDirectConversationClassification() {
        let (vm, _, url, defaults, suiteName) = makeViewModel()
        defer {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            defaults.removePersistentDomain(forName: suiteName)
        }

        let peer = PeerID(str: "0102030405060708")
        let direct = ConversationID.directPeer(peer)
        let mesh = ConversationID.mesh
        let msg = BitchatMessage(id: "m1", sender: "A", content: "hi", timestamp: Date(), isRelay: false, isPrivate: true, senderPeerID: peer)

        #expect(vm.changeAffectsDirectConversation(.appended(direct, msg)))
        #expect(!vm.changeAffectsDirectConversation(.appended(mesh, msg)))
        #expect(!vm.changeAffectsDirectConversation(.statusChanged(direct, messageID: "m1", .partiallyDelivered(reached: 1, total: 2))))
        #expect(vm.changeAffectsDirectConversation(.statusChanged(direct, messageID: "m1", .delivered(to: "A", at: Date()))))
        #expect(vm.changeAffectsDirectConversation(.migrated(from: mesh, to: direct)))
        #expect(!vm.changeAffectsDirectConversation(.cleared(mesh)))
    }

    @Test("flushPersistedPrivateHistorySynchronously during cold-launch loadAsync merges existing disk history and honors deletions")
    func flushPersistedPrivateHistorySynchronouslyDuringColdLaunchMergesDiskAndHonorsDeletions() async throws {
        let keychain = MockKeychain()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cvm-cold-sync-flush-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("history.enc")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let alice = try NostrIdentity.generate()
        let bob = try NostrIdentity.generate()
        let alicePeer = PeerID(nostr_: alice.publicKeyHex)
        let bobPeer = PeerID(nostr_: bob.publicKeyHex)
        let aliceConv = ConversationID.directPeer(alicePeer)
        let bobConv = ConversationID.directPeer(bobPeer)
        let baseTime = Date()

        // Seed durable history with both Alice and Bob.
        let (seeder, _, _, d0, s0) = makeViewModel(keychain: keychain, historyURL: url)
        defer { d0.removePersistentDomain(forName: s0) }
        seeder.registerNostrKeyMapping(alice.publicKeyHex, for: alicePeer)
        seeder.registerNostrKeyMapping(bob.publicKeyHex, for: bobPeer)
        _ = seeder.conversations.append(
            BitchatMessage(id: "alice-disk-1", sender: "Alice", content: "from yesterday", timestamp: baseTime.addingTimeInterval(-60), isRelay: false, isPrivate: true, senderPeerID: alicePeer),
            to: aliceConv
        )
        _ = seeder.conversations.append(
            BitchatMessage(id: "bob-disk-1", sender: "Bob", content: "delete me", timestamp: baseTime.addingTimeInterval(-30), isRelay: false, isPrivate: true, senderPeerID: bobPeer),
            to: bobConv
        )
        seeder.flushPersistedPrivateHistorySynchronously()
        #expect(FileManager.default.fileExists(atPath: url.path))

        // Cold-launch a new ViewModel (`loadAsync` still in flight), append a live message
        // to Alice, delete Bob's conversation, and flush synchronously before `loadAsync` settles.
        let (coldVM, _, _, d1, s1) = makeViewModel(keychain: keychain, historyURL: url)
        defer { d1.removePersistentDomain(forName: s1) }
        #expect(coldVM.isInitialPrivateHistoryRestorePending)
        _ = coldVM.conversations.append(
            BitchatMessage(id: "alice-live-2", sender: "Alice", content: "arrived cold", timestamp: baseTime, isRelay: false, isPrivate: true, senderPeerID: alicePeer),
            to: aliceConv
        )
        await SharedStateTestGate.shared.withSharedAccess {
            coldVM.deleteInboxConversation(peerID: bobPeer, pinKey: bobPeer.id, isGroup: false)
        }
        #expect(!coldVM.isInitialPrivateHistoryRestorePending)

        // Verify disk immediately contains both Alice messages and zero Bob messages without waiting.
        let verifier = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: url,
            persistenceEnabledProvider: { true }
        )
        let onDisk = try #require(verifier.load())
        #expect(onDisk.messagesByPeerID[alicePeer.id]?.map(\.id) == ["alice-disk-1", "alice-live-2"])
        #expect(onDisk.messagesByPeerID[bobPeer.id] == nil)

        // Let the superseded off-main `loadAsync` callback hop back to @MainActor and verify
        // it neither resurrects Bob nor duplicates Alice.
        try? await Task.sleep(for: .milliseconds(50))
        #expect(coldVM.conversations.conversationsByID[aliceConv]?.messages.map(\.id) == ["alice-disk-1", "alice-live-2"])
        #expect(coldVM.conversations.conversationsByID[bobConv]?.messages.isEmpty ?? true)
    }

    @Test("EncryptedHistoryStore.save(synchronous: true) while loadAsync is in flight merges disk and live snapshots")
    func encryptedHistoryStoreSynchronousSaveWhileLoadInFlightMergesDiskAndLiveSnapshots() async throws {
        let keychain = MockKeychain()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ehs-sync-inflight-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("history.enc")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let peer = PeerID(str: "0123456789abcdef")
        let conv = ConversationID.directPeer(peer)
        let removedThread = PeerID(nostr_: String(repeating: "a", count: 64))
        let keptThread = PeerID(nostr_: String(repeating: "b", count: 64))
        let sharedID = "shared-id"
        let receipt = ScopedReadReceipt(threadID: keptThread.id, messageID: sharedID)
        let tombstone = EncryptedHistoryStore.ThreadTombstone(threadID: removedThread.id, messageID: sharedID)
        let t0 = Date()

        let seededConversations = ConversationStore()
        _ = seededConversations.append(
            BitchatMessage(id: "disk-1", sender: "Alice", content: "seeded", timestamp: t0.addingTimeInterval(-20), isRelay: false, isPrivate: true, senderPeerID: peer),
            to: conv
        )
        for thread in [removedThread, keptThread] {
            _ = seededConversations.append(
                BitchatMessage(id: sharedID, sender: "Alice", content: "seeded", timestamp: t0, isRelay: false, isPrivate: true, senderPeerID: thread),
                to: .directPeer(thread)
            )
        }
        let writer = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: url,
            persistenceEnabledProvider: { true }
        )
        writer.save(from: seededConversations, nostrKeyMapping: [:], synchronous: true)

        let reader = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: url,
            persistenceEnabledProvider: { true }
        )
        var asyncCallbackFired = false
        reader.loadAsync { _ in
            asyncCallbackFired = true
        }

        let liveConversations = ConversationStore()
        _ = liveConversations.append(
            BitchatMessage(id: "live-2", sender: "Alice", content: "live", timestamp: t0, isRelay: false, isPrivate: true, senderPeerID: peer),
            to: conv
        )
        _ = liveConversations.append(
            BitchatMessage(id: sharedID, sender: "Alice", content: "seeded", timestamp: t0, isRelay: false, isPrivate: true, senderPeerID: keptThread),
            to: .directPeer(keptThread)
        )
        reader.recordDeletedPrivateMessages(messageIDs: [], threadMessages: [tombstone], keys: [])
        reader.save(
            from: liveConversations, nostrKeyMapping: [:],
            scopedReadReceipts: [receipt], scopedWithheldReadReceipts: [receipt], synchronous: true
        )

        let verifier = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: url,
            persistenceEnabledProvider: { true }
        )
        let merged = try #require(verifier.load())
        #expect(merged.messagesByPeerID[peer.id]?.map(\.id) == ["disk-1", "live-2"])

        #expect(merged.messagesByPeerID[removedThread.id] == nil)
        #expect(merged.messagesByPeerID[keptThread.id]?.map(\.id) == [sharedID])
        #expect(merged.deletedThreadMessages == [tombstone])
        #expect(merged.scopedReadReceipts == [receipt])
        #expect(merged.scopedWithheldReadReceipts == [receipt])

        // Standalone `loadAsync` callers still receive their completion callback.
        #expect(await TestHelpers.waitUntil({ asyncCallbackFired }, timeout: TestConstants.settleTimeout))
    }

    @Test("Cold-launch pruning, ephemeral switch, and Everyday termination clean expired and ephemeral Blossom cache files")
    func coldLaunchPruneAndTerminationCleanBlossomCache() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let keychain = MockKeychain()
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("cvm-cold-blossom-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent("history.enc")
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("cvm-cold-blossom-cache-\(UUID().uuidString)", isDirectory: true)
            defer {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                try? FileManager.default.removeItem(at: isolatedCache)
            }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                let (expiredDesc, expiredPlain) = try makeRemoteDescriptor(filename: "cold-expired.jpg")
                let (freshDesc, freshPlain) = try makeRemoteDescriptor(filename: "cold-fresh.jpg")
                let (ephDesc, ephPlain) = try makeRemoteDescriptor(filename: "term-ephemeral.jpg")
                defer {
                    BlossomMediaService.removeCachedDecryptedFile(for: expiredDesc)
                    BlossomMediaService.removeCachedDecryptedFile(for: freshDesc)
                    BlossomMediaService.removeCachedDecryptedFile(for: ephDesc)
                }

                let expiredPeer = PeerID(str: "2233445566778801")
                let freshPeer = PeerID(str: "2233445566778802")
                let ephPeer = PeerID(str: "2233445566778803")
                let now = Date()
                let past25Hours = now.addingTimeInterval(-(25 * 3_600))

                let (vm1, _, _, d1, s1) = makeViewModel(keychain: keychain, historyURL: url)
                defer { d1.removePersistentDomain(forName: s1) }
                // Wait for vm1's initial loadAsync before seeding & sealing so nothing overwrites our custom timestamp save.
                let vm1Ready = await TestHelpers.waitUntil(
                    { !vm1.encryptedHistoryStore.isLoadInFlight },
                    timeout: TestConstants.settleTimeout
                )
                #expect(vm1Ready)

                // Append while timer is `.off` so `changes.sink` does not pre-prune `cold-expired-msg`,
                // then set `.hours24` on the store and save as of `past25Hours`.
                _ = vm1.conversations.append(
                    BitchatMessage(
                        id: "cold-expired-msg",
                        sender: "Alice",
                        content: try EncryptedRemoteMedia.encodeMarker(expiredDesc),
                        timestamp: past25Hours,
                        isRelay: false,
                        isPrivate: true,
                        senderPeerID: expiredPeer
                    ),
                    to: .directPeer(expiredPeer)
                )
                _ = vm1.conversations.append(
                    BitchatMessage(
                        id: "cold-fresh-msg",
                        sender: "Bob",
                        content: try EncryptedRemoteMedia.encodeMarker(freshDesc),
                        timestamp: now,
                        isRelay: false,
                        isPrivate: true,
                        senderPeerID: freshPeer
                    ),
                    to: .directPeer(freshPeer)
                )
                vm1.historyPersistTask?.cancel()
                vm1.historyPersistTask = nil
                vm1.encryptedHistoryStore.setTimer(.hours24, for: expiredPeer)
                #expect(vm1.conversations.conversationsByID[.directPeer(expiredPeer)]?.messages.map(\.id) == ["cold-expired-msg"])
                vm1.encryptedHistoryStore.save(
                    from: vm1.conversations,
                    nostrKeyMapping: vm1.nostrKeyMapping,
                    now: past25Hours,
                    synchronous: true
                )
                #expect(FileManager.default.fileExists(atPath: url.path))

                // Precache after vm1's initial loadAsync finishes so vm2's cold-launch
                // pruning + orphan sweep directly proves expired media is removed and fresh survives.
                _ = try #require(BlossomMediaService.precacheDecryptedFile(plaintext: expiredPlain, descriptor: expiredDesc, defaults: d1))
                _ = try #require(BlossomMediaService.precacheDecryptedFile(plaintext: freshPlain, descriptor: freshDesc, defaults: d1))
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: expiredDesc) != nil)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: freshDesc) != nil)

                let (vm2, _, _, d2, s2) = makeViewModel(keychain: keychain, historyURL: url)
                defer { d2.removePersistentDomain(forName: s2) }
                let restored = await TestHelpers.waitUntil(
                    {
                        !vm2.encryptedHistoryStore.isLoadInFlight
                            && vm2.conversations.conversationsByID[.directPeer(freshPeer)]?.messages.map(\.id) == ["cold-fresh-msg"]
                    },
                    timeout: TestConstants.settleTimeout
                )
                #expect(restored)
                #expect(vm2.conversations.conversationsByID[.directPeer(expiredPeer)] == nil)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: expiredDesc) == nil)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: freshDesc) != nil)

                // Precache ephemeral attachment after restore settles, verify explicit `.ephemeral`
                // switch only invalidates that chat (leaving another ephemeral chat's RAM cache intact)
                // while `invalidateUnpersistedEncryptedRemoteMedia()` sweeps all unpersisted media.
                let otherEphPeer = PeerID(str: "aa11bb22cc33dd04")
                let (otherEphDesc, otherEphPlain) = try makeRemoteDescriptor(filename: "other-eph.jpg")
                vm2.encryptedHistoryStore.setTimer(.ephemeral, for: otherEphPeer)
                _ = vm2.conversations.append(
                    BitchatMessage(
                        id: "other-eph-msg",
                        sender: "Dave",
                        content: try EncryptedRemoteMedia.encodeMarker(otherEphDesc),
                        timestamp: Date(),
                        isRelay: false,
                        isPrivate: true,
                        senderPeerID: otherEphPeer
                    ),
                    to: .directPeer(otherEphPeer)
                )
                _ = BlossomMediaService.precacheDecryptedFile(plaintext: otherEphPlain, descriptor: otherEphDesc, defaults: d2, allowDiskCache: false)
                #expect(BlossomMediaService.cachedEphemeralPlaintext(for: otherEphDesc) == otherEphPlain)

                // A stray Blossom marker in a non-direct public timeline must never retain unpersisted DM media.
                _ = vm2.conversations.append(
                    BitchatMessage(
                        id: "public-spoof-msg",
                        sender: "Eve",
                        content: try EncryptedRemoteMedia.encodeMarker(ephDesc),
                        timestamp: Date(),
                        isRelay: false,
                        isPrivate: false
                    ),
                    to: .mesh
                )

                // A shared cache key with a different extension (e.g. `.png` in an ephemeral chat
                // while `.jpg` is still persisted) must unlink `.png` without erasing `.jpg` or its RAM entry.
                let pngSameHashDesc = EncryptedRemoteMediaDescriptor(
                    v: freshDesc.v,
                    u: freshDesc.u,
                    k: freshDesc.k,
                    h: freshDesc.h,
                    p: freshDesc.p,
                    m: "image/png",
                    n: "cold-fresh.png",
                    s: freshDesc.s
                )
                defer { BlossomMediaService.removeCachedDecryptedFile(for: pngSameHashDesc) }
                _ = BlossomMediaService.precacheDecryptedFile(plaintext: freshPlain, descriptor: freshDesc, defaults: d2, allowDiskCache: false)
                _ = try #require(BlossomMediaService.precacheDecryptedFile(plaintext: freshPlain, descriptor: pngSameHashDesc, defaults: d2))
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: pngSameHashDesc) != nil)

                _ = try #require(BlossomMediaService.precacheDecryptedFile(plaintext: ephPlain, descriptor: ephDesc, defaults: d2))
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: ephDesc) != nil)
                _ = vm2.conversations.append(
                    BitchatMessage(
                        id: "eph-msg",
                        sender: "Carol",
                        content: try EncryptedRemoteMedia.encodeMarker(ephDesc),
                        timestamp: Date(),
                        isRelay: false,
                        isPrivate: true,
                        senderPeerID: ephPeer
                    ),
                    to: .directPeer(ephPeer)
                )
                _ = vm2.conversations.append(
                    BitchatMessage(
                        id: "eph-png-same-hash-msg",
                        sender: "Carol",
                        content: try EncryptedRemoteMedia.encodeMarker(pngSameHashDesc),
                        timestamp: Date(),
                        isRelay: false,
                        isPrivate: true,
                        senderPeerID: ephPeer
                    ),
                    to: .directPeer(ephPeer)
                )
                vm2.setDisappearingTimer(.ephemeral, for: ephPeer)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: ephDesc) == nil)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: pngSameHashDesc) == nil)
                #expect(BlossomMediaService.cachedEphemeralPlaintext(for: freshDesc) == freshPlain)
                #expect(BlossomMediaService.cachedEphemeralPlaintext(for: otherEphDesc) == otherEphPlain)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: freshDesc) != nil)

                // Promoting an `.off` alias into an `.ephemeral` peer via `migratePrivateChat`
                // must also purge the unpersisted Blossom cache immediately.
                let (migDesc, migPlain) = try makeRemoteDescriptor(filename: "migrated-eph.jpg")
                defer { BlossomMediaService.removeCachedDecryptedFile(for: migDesc) }
                let oldMigPeer = PeerID(str: "4455667788990011")
                let newMigPeer = PeerID(str: "4455667788990022")
                vm2.encryptedHistoryStore.setTimer(.ephemeral, for: newMigPeer)
                _ = try #require(BlossomMediaService.precacheDecryptedFile(plaintext: migPlain, descriptor: migDesc, defaults: d2))
                _ = vm2.conversations.append(
                    BitchatMessage(
                        id: "mig-eph-msg",
                        sender: "Frank",
                        content: try EncryptedRemoteMedia.encodeMarker(migDesc),
                        timestamp: Date(),
                        isRelay: false,
                        isPrivate: true,
                        senderPeerID: oldMigPeer
                    ),
                    to: .directPeer(oldMigPeer)
                )
                vm2.migratePrivateChat(from: oldMigPeer, to: newMigPeer)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: migDesc) == nil)

                // Also verify global `invalidateUnpersistedEncryptedRemoteMedia()` purges all unpersisted media.
                _ = try #require(BlossomMediaService.precacheDecryptedFile(plaintext: ephPlain, descriptor: ephDesc, defaults: d2))
                vm2.invalidateUnpersistedEncryptedRemoteMedia()
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: ephDesc) == nil)
                #expect(BlossomMediaService.cachedEphemeralPlaintext(for: otherEphDesc) == nil)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: freshDesc) != nil)
            }
        }
    }

    @Test("Cold launch sweeps Blossom orphans on .empty, preserves cache on .unavailable and .failed, and suppresses stale protected-data recovery")
    func coldLaunchEmptyOutcomeSweepsOrphansWhileUnavailableAndFailedPreserveCache() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("cvm-empty-orphan-cache-\(UUID().uuidString)", isDirectory: true)
            let missingHistoryURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("cvm-empty-orphan-hist-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent("history.enc")
            let unreadableHistoryURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("cvm-unavail-hist-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent("history.enc")
            let corruptHistoryURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("cvm-corrupt-hist-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent("history.enc")
            defer {
                try? FileManager.default.removeItem(at: isolatedCache)
                try? FileManager.default.removeItem(at: missingHistoryURL.deletingLastPathComponent())
                try? FileManager.default.removeItem(at: unreadableHistoryURL.deletingLastPathComponent())
                try? FileManager.default.removeItem(at: corruptHistoryURL.deletingLastPathComponent())
            }

            let (orphanDesc, orphanPlain) = try makeRemoteDescriptor(filename: "empty-orphan.jpg")
            let cacheSuite = "cvm-empty-orphan-defaults-\(UUID().uuidString)"
            let cacheDefaults = try #require(UserDefaults(suiteName: cacheSuite))
            defer { cacheDefaults.removePersistentDomain(forName: cacheSuite) }
            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                // 1. History unreadable (.unavailable: directory at file URL): must NOT wipe cache.
                try FileManager.default.createDirectory(at: unreadableHistoryURL, withIntermediateDirectories: true)
                _ = try #require(BlossomMediaService.precacheDecryptedFile(plaintext: orphanPlain, descriptor: orphanDesc, defaults: cacheDefaults))
                let (vmUnavailable, _, _, d1, s1) = makeViewModel(historyURL: unreadableHistoryURL)
                defer { d1.removePersistentDomain(forName: s1) }
                let settledUnavail = await TestHelpers.waitUntil(
                    { !vmUnavailable.encryptedHistoryStore.isLoadInFlight },
                    timeout: TestConstants.settleTimeout
                )
                #expect(settledUnavail)
                #expect(vmUnavailable.encryptedHistoryStore.isLoadUnavailable)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: orphanDesc) != nil)

                // 2. History corrupt (.failed: invalid ciphertext bytes): marks store unavailable so subsequent saves cannot silently overwrite corrupt history, while still preserving cached Blossom media.
                try FileManager.default.createDirectory(at: corruptHistoryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let rawCorruptBytes = Data("not-valid-chacha-ciphertext".utf8)
                try rawCorruptBytes.write(to: corruptHistoryURL, options: .atomic)
                // The key is still there. Without it the file would be removed.
                let corruptKeychain = MockKeychain()
                #expect(corruptKeychain.saveIdentityKey(Data(repeating: 7, count: 32), forKey: "privateHistoryEncryptionKey"))
                let (vmCorrupt, _, _, dCorrupt, sCorrupt) = makeViewModel(keychain: corruptKeychain, historyURL: corruptHistoryURL)
                defer { dCorrupt.removePersistentDomain(forName: sCorrupt) }
                let settledCorrupt = await TestHelpers.waitUntil(
                    { !vmCorrupt.encryptedHistoryStore.isLoadInFlight },
                    timeout: TestConstants.settleTimeout
                )
                #expect(settledCorrupt)
                #expect(vmCorrupt.encryptedHistoryStore.isLoadUnavailable)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: orphanDesc) != nil)
                #expect(try Data(contentsOf: corruptHistoryURL) == rawCorruptBytes)

                // 3. Stale-generation protected-data recovery after clearPersistedHistory() must NOT fire onProtectedDataRecovery.
                let staleHistoryURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("cvm-stale-recovery-\(UUID().uuidString)", isDirectory: true)
                    .appendingPathComponent("history.enc")
                try FileManager.default.createDirectory(at: staleHistoryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: staleHistoryURL.deletingLastPathComponent()) }

                let staleKeychain = MockKeychain()
                let writerStore = EncryptedHistoryStore(
                    keychain: staleKeychain,
                    fileURL: staleHistoryURL,
                    persistenceEnabledProvider: { true }
                )
                let recoveryPeer = PeerID(str: "5566778899001122")
                let recoveryConversations = ConversationStore()
                _ = recoveryConversations.append(
                    BitchatMessage(
                        id: "stale-recovery-msg",
                        sender: "Grace",
                        content: "sealed",
                        timestamp: Date(),
                        isRelay: false,
                        isPrivate: true,
                        senderPeerID: recoveryPeer
                    ),
                    to: .directPeer(recoveryPeer)
                )
                writerStore.save(from: recoveryConversations, nostrKeyMapping: [:], synchronous: true)
                let sealedBytes = try Data(contentsOf: staleHistoryURL)

                let readAttemptLock = NSLock()
                nonisolated(unsafe) var readAttempts = 0
                let staleStore = EncryptedHistoryStore(
                    keychain: staleKeychain,
                    fileURL: staleHistoryURL,
                    persistenceEnabledProvider: { true },
                    readData: { _ in
                        let attempt = readAttemptLock.withLock { () -> Int in
                            readAttempts += 1
                            return readAttempts
                        }
                        if attempt == 1 {
                            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
                        }
                        return sealedBytes
                    }
                )
                let initialFailed = await withCheckedContinuation { continuation in
                    staleStore.loadAsyncWithOutcome { _, shouldPrune in
                        continuation.resume(returning: !shouldPrune)
                    }
                }
                #expect(initialFailed)
                #expect(staleStore.isLoadUnavailable)

                var recoveryFired = false
                staleStore.onProtectedDataRecovery = { _, _ in
                    recoveryFired = true
                }
                // `retryLoadAfterProtectedDataAvailable` enqueues `readData` (attempt 2) onto FIFO `ioQueue`;
                // calling `clearPersistedHistory()` bumps generation first, then drains `ioQueue` cleanly without blocking it.
                await withCheckedContinuation { continuation in
                    staleStore.retryLoadAfterProtectedDataAvailable {
                        continuation.resume()
                    }
                    staleStore.clearPersistedHistory()
                }
                #expect(readAttemptLock.withLock { readAttempts } == 2)
                #expect(!recoveryFired)

                // 4. History missing (.empty): must sweep unreferenced Blossom orphan from disk.
                let (vmEmpty, _, _, d2, s2) = makeViewModel(historyURL: missingHistoryURL)
                defer { d2.removePersistentDomain(forName: s2) }
                let settledEmpty = await TestHelpers.waitUntil(
                    { !vmEmpty.encryptedHistoryStore.isLoadInFlight },
                    timeout: TestConstants.settleTimeout
                )
                #expect(settledEmpty)
                #expect(!vmEmpty.encryptedHistoryStore.isLoadUnavailable)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: orphanDesc) == nil)

                // 5. Protected-data unlock restoring an `.ephemeral` timer must fence an in-flight download started while locked.
                let lockedEphHistoryURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("cvm-locked-eph-\(UUID().uuidString)", isDirectory: true)
                    .appendingPathComponent("history.enc")
                try FileManager.default.createDirectory(at: lockedEphHistoryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: lockedEphHistoryURL.deletingLastPathComponent()) }

                let lockedEphKeychain = MockKeychain()
                let lockedEphPeer = PeerID(str: "6677889900112233")
                let ephWriterStore = EncryptedHistoryStore(
                    keychain: lockedEphKeychain,
                    fileURL: lockedEphHistoryURL,
                    persistenceEnabledProvider: { true }
                )
                ephWriterStore.setTimer(.ephemeral, for: lockedEphPeer)
                ephWriterStore.save(from: ConversationStore(), nostrKeyMapping: [:], synchronous: true)
                let sealedEphTimerBytes = try Data(contentsOf: lockedEphHistoryURL)

                let ephReadLock = NSLock()
                nonisolated(unsafe) var ephReadAttempts = 0
                let lockedEphStore = EncryptedHistoryStore(
                    keychain: lockedEphKeychain,
                    fileURL: lockedEphHistoryURL,
                    persistenceEnabledProvider: { true },
                    readData: { _ in
                        let attempt = ephReadLock.withLock { () -> Int in
                            ephReadAttempts += 1
                            return ephReadAttempts
                        }
                        if attempt == 1 {
                            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
                        }
                        return sealedEphTimerBytes
                    }
                )
                let lockedSuite = "cvm-locked-eph-defaults-\(UUID().uuidString)"
                let lockedDefaults = try #require(UserDefaults(suiteName: lockedSuite))
                PrivacyModeSettings.setMode(.everyday, in: lockedDefaults)
                PrivacyModeSettings.setPersistPrivateHistory(true, in: lockedDefaults)
                defer { lockedDefaults.removePersistentDomain(forName: lockedSuite) }

                let (vmLocked, _, _, _, _) = makeViewModel(
                    keychain: lockedEphKeychain,
                    historyURL: lockedEphHistoryURL,
                    readReceiptsDefaults: lockedDefaults,
                    encryptedHistoryStore: lockedEphStore
                )
                let settledLocked = await TestHelpers.waitUntil(
                    { !vmLocked.encryptedHistoryStore.isLoadInFlight },
                    timeout: TestConstants.settleTimeout
                )
                #expect(settledLocked)
                #expect(vmLocked.encryptedHistoryStore.isLoadUnavailable)

                let lockedEphPlain = TestImageFixtures.makeJPEG(width: 2, height: 2, comment: Data(UUID().uuidString.utf8))
                let lockedEphSealed = try EncryptedRemoteMedia.seal(plaintext: lockedEphPlain)
                let lockedEphDesc = EncryptedRemoteMediaDescriptor(
                    v: EncryptedRemoteMediaDescriptor.currentVersion,
                    u: "https://blossom.example.com/\(lockedEphSealed.cipherSha256Hex)",
                    k: Base64URLCoding.encode(lockedEphSealed.keyData),
                    h: lockedEphSealed.cipherSha256Hex,
                    p: lockedEphSealed.plainSha256Hex,
                    m: "image/jpeg",
                    n: "locked-eph.jpg",
                    s: lockedEphPlain.count
                )
                defer { BlossomMediaService.removeCachedDecryptedFile(for: lockedEphDesc) }
                _ = vmLocked.conversations.append(
                    BitchatMessage(
                        id: "locked-eph-live-msg",
                        sender: "Heidi",
                        content: try EncryptedRemoteMedia.encodeMarker(lockedEphDesc),
                        timestamp: Date(),
                        isRelay: false,
                        isPrivate: true,
                        senderPeerID: lockedEphPeer
                    ),
                    to: .directPeer(lockedEphPeer)
                )

                let requestEntered = AsyncSignalGate()
                let releaseRequest = AsyncSignalGate()
                let delayedBlossom = BlossomMediaService(
                    defaults: lockedDefaults,
                    dependencies: BlossomMediaDependencies(
                        awaitTorReady: { true },
                        isNetworkActivationAllowed: { true },
                        performRequest: { _, _ in
                            await requestEntered.signal()
                            await releaseRequest.wait()
                            return (lockedEphSealed.ciphertext, 200)
                        },
                        now: { Date() }
                    )
                )
                let downloadTask = Task {
                    try await delayedBlossom.downloadAndDecryptData(lockedEphDesc, allowDiskCache: true)
                }
                await requestEntered.wait()

                await withCheckedContinuation { continuation in
                    vmLocked.encryptedHistoryStore.retryLoadAfterProtectedDataAvailable {
                        continuation.resume()
                    }
                }
                #expect(vmLocked.encryptedHistoryStore.timer(for: lockedEphPeer) == .ephemeral)
                await releaseRequest.signal()

                await #expect(throws: CancellationError.self) {
                    _ = try await downloadTask.value
                }
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: lockedEphDesc) == nil)
                #expect(BlossomMediaService.cachedEphemeralPlaintext(for: lockedEphDesc) == nil)
            }
        }
    }

    @Test("Permission-denied history parent directory returns unavailable and preserves Blossom cache while true ENOENT prunes orphans")
    func permissionDeniedHistoryDirectoryPreservesBlossomCacheWhileMissingFilePrunes() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("cvm-eacces-cache-\(UUID().uuidString)", isDirectory: true)
            let historyDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("cvm-eacces-hist-\(UUID().uuidString)", isDirectory: true)
            let historyURL = historyDir.appendingPathComponent("history.enc")
            try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: historyDir.path)
                try? FileManager.default.removeItem(at: historyDir)
                try? FileManager.default.removeItem(at: isolatedCache)
            }

            let cacheSuite = "cvm-eacces-defaults-\(UUID().uuidString)"
            let cacheDefaults = try #require(UserDefaults(suiteName: cacheSuite))
            defer { cacheDefaults.removePersistentDomain(forName: cacheSuite) }

            let keychain = MockKeychain()
            let (desc, plaintext) = try makeRemoteDescriptor(filename: "sealed-attachment.jpg")
            let peer = PeerID(str: "7788990011223344")
            let marker = try EncryptedRemoteMedia.encodeMarker(desc)
            let conversations = ConversationStore()
            _ = conversations.append(
                BitchatMessage(
                    id: "sealed-media-msg",
                    sender: "Alice",
                    content: marker,
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peer
                ),
                to: .directPeer(peer)
            )
            let writerStore = EncryptedHistoryStore(
                keychain: keychain,
                fileURL: historyURL,
                persistenceEnabledProvider: { true }
            )
            writerStore.save(from: conversations, nostrKeyMapping: [:], synchronous: true)

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                _ = try #require(
                    BlossomMediaService.precacheDecryptedFile(
                        plaintext: plaintext,
                        descriptor: desc,
                        defaults: cacheDefaults
                    )
                )

                // Deny directory traversal (EACCES) while cache remains accessible.
                try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: historyDir.path)

                let directStore = EncryptedHistoryStore(
                    keychain: keychain,
                    fileURL: historyURL,
                    persistenceEnabledProvider: { true }
                )
                let (directSnapshot, directShouldPrune) = await withCheckedContinuation { continuation in
                    directStore.loadAsyncWithOutcome { snapshot, shouldPrune in
                        continuation.resume(returning: (snapshot, shouldPrune))
                    }
                }
                #expect(directSnapshot == nil)
                #expect(!directShouldPrune)
                #expect(directStore.isLoadUnavailable)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: desc) != nil)

                let (vmDenied, _, _, dDenied, sDenied) = makeViewModel(
                    keychain: keychain,
                    historyURL: historyURL
                )
                defer { dDenied.removePersistentDomain(forName: sDenied) }
                let settledDenied = await TestHelpers.waitUntil(
                    { !vmDenied.encryptedHistoryStore.isLoadInFlight },
                    timeout: TestConstants.settleTimeout
                )
                #expect(settledDenied)
                #expect(vmDenied.encryptedHistoryStore.isLoadUnavailable)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: desc) != nil)

                // Restore traversal and remove the history file so the store sees true ENOENT.
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: historyDir.path)
                try FileManager.default.removeItem(at: historyURL)

                let missingStore = EncryptedHistoryStore(
                    keychain: keychain,
                    fileURL: historyURL,
                    persistenceEnabledProvider: { true }
                )
                let (missingSnapshot, missingShouldPrune) = await withCheckedContinuation { continuation in
                    missingStore.loadAsyncWithOutcome { snapshot, shouldPrune in
                        continuation.resume(returning: (snapshot, shouldPrune))
                    }
                }
                #expect(missingSnapshot == nil)
                #expect(missingShouldPrune)
                #expect(!missingStore.isLoadUnavailable)

                let (vmMissing, _, _, dMissing, sMissing) = makeViewModel(
                    keychain: keychain,
                    historyURL: historyURL
                )
                defer { dMissing.removePersistentDomain(forName: sMissing) }
                let settledMissing = await TestHelpers.waitUntil(
                    { !vmMissing.encryptedHistoryStore.isLoadInFlight },
                    timeout: TestConstants.settleTimeout
                )
                #expect(settledMissing)
                #expect(!vmMissing.encryptedHistoryStore.isLoadUnavailable)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: desc) == nil)
            }
        }
    }

    @Test("RAM-only chats, disabled history, peer aliases, and unloaded timers force-redact local notifications")
    func ramOnlyLocalNotificationsRedactAcrossHistoryTimersAliasesAndLoad() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            var delivered: [UNNotificationRequest] = []
            var deps = NotificationService.Dependencies.noop
            deps.deliver = { delivered.append($0) }
            let notifService = NotificationService(
                isRunningTestsProvider: { false },
                dependencies: deps,
                hidePreviewsProvider: { false }
            )

            let (vm, _, url, defaults, suiteName) = makeViewModel(notificationService: notifService)
            defer {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                defaults.removePersistentDomain(forName: suiteName)
            }

            // Wait for cold-launch async history load to settle before testing unredacted baseline.
            let regularPeer = PeerID(str: "0102030405060708")
            #expect(await TestHelpers.waitUntil(
                { vm.allowsEncryptedMediaDiskCache(for: regularPeer) },
                timeout: TestConstants.settleTimeout
            ))

            let groupPeer = PeerID(str: "group_11223344556677889900aabbccddeeff")
            vm.notifyPrivateMessage(from: "Alice", message: "hello clear", peerID: regularPeer, isCatchUp: false)
            vm.notifyGroupMessage(from: "Bob", groupName: "Crew", message: "group clear", groupPeerID: groupPeer, isCatchUp: false)
            #expect(delivered.count == 2)
            #expect(delivered[0].content.title.contains("Alice"))
            #expect(delivered[0].content.body == "hello clear")
            #expect(delivered[1].content.title.contains("Bob"))
            #expect(delivered[1].content.title.contains("Crew"))
            #expect(delivered[1].content.body == "group clear")

            // Muting reads the ViewModel's isolated UserDefaults store rather than `.standard`.
            delivered.removeAll()
            #expect(vm.toggleConversationMute(for: regularPeer, in: defaults))
            #expect(vm.toggleConversationMute(for: groupPeer, in: defaults))
            vm.notifyPrivateMessage(from: "Alice", message: "muted dm", peerID: regularPeer, isCatchUp: false)
            vm.notifyGroupMessage(from: "Bob", groupName: "Crew", message: "muted group", groupPeerID: groupPeer, isCatchUp: false)
            vm.notifyGroupInvite(from: "Bob", groupName: "Crew", notice: "Bob added you to Crew", groupPeerID: groupPeer)
            #expect(delivered.isEmpty)
            #expect(!vm.toggleConversationMute(for: regularPeer, in: defaults))
            #expect(!vm.toggleConversationMute(for: groupPeer, in: defaults))

            // Disabling private history persistence force-redacts DM, group, and group invite notifications.
            delivered.removeAll()
            PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: NotificationCenter())
            vm.notifyPrivateMessage(from: "Alice", message: "no history dm", peerID: regularPeer, isCatchUp: false)
            vm.notifyGroupMessage(from: "Bob", groupName: "Crew", message: "no history group", groupPeerID: groupPeer, isCatchUp: false)
            vm.notifyGroupInvite(from: "Bob", groupName: "Crew", notice: "Bob added you to Crew", groupPeerID: groupPeer)
            #expect(delivered.count == 3)
            #expect(!delivered[0].content.title.contains("Alice"))
            #expect(!delivered[0].content.body.contains("no history dm"))
            #expect(!delivered[1].content.title.contains("Bob"))
            #expect(!delivered[1].content.title.contains("Crew"))
            #expect(!delivered[1].content.body.contains("no history group"))
            #expect(!delivered[2].content.title.contains("Crew"))
            #expect(!delivered[2].content.body.contains("Crew"))

            // Re-enabling history restores cleartext for non-ephemeral chats, while `.ephemeral` still redacts.
            delivered.removeAll()
            PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults, notificationCenter: NotificationCenter())
            vm.setDisappearingTimer(.ephemeral, for: groupPeer)
            vm.notifyGroupMessage(from: "Bob", groupName: "Crew", message: "ram only group", groupPeerID: groupPeer, isCatchUp: false)
            #expect(delivered.count == 1)
            #expect(!delivered[0].content.title.contains("Bob"))
            #expect(!delivered[0].content.title.contains("Crew"))
            #expect(!delivered[0].content.body.contains("ram only group"))

            // Peer alias resolution: `.ephemeral` on 64-hex stable key redacts notifications for 16-hex short ID.
            delivered.removeAll()
            let noiseKey = TestHelpers.generateRandomData(length: 32)
            let stablePeer = PeerID(hexData: noiseKey)
            let shortPeer = PeerID(publicKey: noiseKey)
            vm.setDisappearingTimer(.ephemeral, for: stablePeer)
            vm.notifyPrivateMessage(from: "Carol", message: "alias secret", peerID: shortPeer, isCatchUp: false)
            #expect(delivered.count == 1)
            #expect(!delivered[0].content.title.contains("Carol"))
            #expect(!delivered[0].content.body.contains("alias secret"))

            // Fail closed when history timers could not be loaded (e.g. locked device / EPERM).
            delivered.removeAll()
            let lockedURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("cvm-locked-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent("history.enc")
            try FileManager.default.createDirectory(at: lockedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("sealed".utf8).write(to: lockedURL)
            defer { try? FileManager.default.removeItem(at: lockedURL.deletingLastPathComponent()) }
            let lockedStore = EncryptedHistoryStore(
                keychain: MockKeychain(),
                fileURL: lockedURL,
                persistenceEnabledProvider: { true },
                readData: { _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)) }
            )
            #expect(lockedStore.load() == nil)
            let (lockedVM, _, _, lockedDefaults, lockedSuite) = makeViewModel(
                historyURL: lockedURL,
                encryptedHistoryStore: lockedStore,
                notificationService: notifService
            )
            defer { lockedDefaults.removePersistentDomain(forName: lockedSuite) }
            lockedVM.notifyPrivateMessage(from: "Dave", message: "locked secret", peerID: regularPeer, isCatchUp: false)
            #expect(delivered.count == 1)
            #expect(!delivered[0].content.title.contains("Dave"))
            #expect(!delivered[0].content.body.contains("locked secret"))
        }
    }

    @Test("Verified group SignedNostrBinding and 64-hex nostrKeyMapping aliases redact local notifications")
    func linkedGroupBindingAndNostrMappingAliasesRedactLocalNotifications() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            var delivered: [UNNotificationRequest] = []
            var deps = NotificationService.Dependencies.noop
            deps.deliver = { delivered.append($0) }
            let notifService = NotificationService(
                isRunningTestsProvider: { false },
                dependencies: deps,
                hidePreviewsProvider: { false }
            )

            let keychain = MockKeychain()
            let identityManager = SecureIdentityStateManager(keychain)
            let (vm, _, url, defaults, suiteName) = makeViewModel(
                keychain: keychain,
                identityManager: identityManager,
                notificationService: notifService
            )
            defer {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                defaults.removePersistentDomain(forName: suiteName)
            }

            // Wait for cold-launch async history load to settle before assertions.
            let settlePeer = PeerID(str: "0102030405060708")
            #expect(await TestHelpers.waitUntil(
                { vm.allowsEncryptedMediaDiskCache(for: settlePeer) },
                timeout: TestConstants.settleTimeout
            ))

            // 1. Group member linked ONLY via verified SignedNostrBinding (no favorite, no 1:1 route).
            let creatorNoise = Curve25519.KeyAgreement.PrivateKey()
            let creatorSigning = Curve25519.Signing.PrivateKey()
            let creatorFP = creatorNoise.publicKey.rawRepresentation.sha256Fingerprint()
            let creatorFull = PeerID(hexData: creatorNoise.publicKey.rawRepresentation)

            let aliceNoise = Curve25519.KeyAgreement.PrivateKey()
            let aliceSigning = Curve25519.Signing.PrivateKey()
            let aliceNoiseKey = aliceNoise.publicKey.rawRepresentation
            let aliceFP = aliceNoiseKey.sha256Fingerprint()
            let aliceStable = PeerID(hexData: aliceNoiseKey)
            let aliceShort = PeerID(publicKey: aliceNoiseKey)
            let aliceNostr = try NostrIdentity.generate()
            let aliceAccount = PeerID(nostr_: aliceNostr.publicKeyHex)

            identityManager.upsertCryptographicIdentity(
                fingerprint: creatorFP,
                noisePublicKey: creatorNoise.publicKey.rawRepresentation,
                signingPublicKey: creatorSigning.publicKey.rawRepresentation,
                claimedNickname: "Creator"
            )
            identityManager.upsertCryptographicIdentity(
                fingerprint: aliceFP,
                noisePublicKey: aliceNoiseKey,
                signingPublicKey: aliceSigning.publicKey.rawRepresentation,
                claimedNickname: "Alice"
            )

            let groupID = TestHelpers.generateRandomData(length: 16)
            let groupKey = TestHelpers.generateRandomData(length: 32)
            let myFP = vm.myNoiseFingerprint()
            let mySigning = vm.mySigningPublicKey()
            let group = BitchatGroup(
                groupID: groupID,
                name: "Ops",
                epoch: 1,
                members: [
                    GroupMember(fingerprint: creatorFP, signingKey: creatorSigning.publicKey.rawRepresentation, nickname: "Creator"),
                    GroupMember(fingerprint: aliceFP, signingKey: aliceSigning.publicKey.rawRepresentation, nickname: "Alice"),
                    GroupMember(fingerprint: myFP, signingKey: mySigning, nickname: "Me")
                ],
                creatorFingerprint: creatorFP
            )
            let inviteBytes = try #require(GroupStatePayload.makeSigned(
                group: group,
                key: groupKey,
                sign: { try? creatorSigning.signature(for: $0) }
            )?.encode())
            vm.groupCoordinator.handleGroupInvitePayload(from: creatorFull, payload: inviteBytes)
            #expect(vm.groupStore.group(withID: groupID) != nil)

            let aliceBinding = try #require(GroupCrypto.makeSignedNostrBinding(
                senderSigningKey: aliceSigning.publicKey.rawRepresentation,
                nostrIdentity: aliceNostr,
                signWithEd25519: { try? aliceSigning.signature(for: $0) }
            ))
            let aliceGroupMsg = try GroupCrypto.sealMessage(
                content: "hello group",
                messageID: "alice-bind-msg-1",
                senderNickname: "Alice",
                senderSigningKey: aliceSigning.publicKey.rawRepresentation,
                senderNostrBinding: aliceBinding,
                timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
                groupID: groupID,
                epoch: 1,
                key: groupKey,
                sign: { try? aliceSigning.signature(for: $0) }
            )
            vm.groupCoordinator.handleGroupMessagePayload(aliceGroupMsg, timestamp: Date())
            #expect(vm.verifiedGroupMemberNostrPubkeyHex(forNoiseKey: aliceNoiseKey) == aliceNostr.publicKeyHex.lowercased())
            #expect(vm.hybridAccountDMConversationKey(forNostrPubkey: aliceNostr.publicKeyHex) == aliceStable)
            #expect(FavoritesPersistenceService.shared.noisePublicKey(forNostrPubkey: aliceNostr.publicKeyHex) == nil)
            #expect(vm.nostrPeerRouteStore.route(forFingerprint: aliceFP) == nil)

            // `.ephemeral` on account DM redacts both 16-hex short ID and 64-hex stable key.
            delivered.removeAll()
            vm.setDisappearingTimer(.ephemeral, for: aliceAccount)
            vm.notifyPrivateMessage(from: "Alice", message: "group bind short secret", peerID: aliceShort, isCatchUp: false)
            vm.notifyPrivateMessage(from: "Alice", message: "group bind stable secret", peerID: aliceStable, isCatchUp: false)
            #expect(delivered.count == 2)
            #expect(!delivered[0].content.title.contains("Alice"))
            #expect(!delivered[0].content.body.contains("group bind short secret"))
            #expect(!delivered[1].content.title.contains("Alice"))
            #expect(!delivered[1].content.body.contains("group bind stable secret"))

            // `.ephemeral` on 64-hex stable key redacts account DM (with and without `nostrKeyMapping[account]`).
            delivered.removeAll()
            vm.setDisappearingTimer(.off, for: aliceAccount)
            vm.setDisappearingTimer(.ephemeral, for: aliceStable)
            vm.notifyPrivateMessage(from: "Alice", message: "unmapped account secret", peerID: aliceAccount, isCatchUp: false)
            vm.registerNostrKeyMapping(aliceNostr.publicKeyHex, for: aliceAccount)
            vm.notifyPrivateMessage(from: "Alice", message: "mapped account secret", peerID: aliceAccount, isCatchUp: false)
            #expect(delivered.count == 2)
            #expect(!delivered[0].content.title.contains("Alice"))
            #expect(!delivered[0].content.body.contains("unmapped account secret"))
            #expect(!delivered[1].content.title.contains("Alice"))
            #expect(!delivered[1].content.body.contains("mapped account secret"))

            // `.ephemeral` on 16-hex short ID also redacts account DM via SignedNostrBinding.
            delivered.removeAll()
            vm.setDisappearingTimer(.off, for: aliceStable)
            vm.setDisappearingTimer(.ephemeral, for: aliceShort)
            vm.notifyPrivateMessage(from: "Alice", message: "short-to-account secret", peerID: aliceAccount, isCatchUp: false)
            #expect(delivered.count == 1)
            #expect(!delivered[0].content.title.contains("Alice"))
            #expect(!delivered[0].content.body.contains("short-to-account secret"))

            // Location-bound GeoDM sharing the same Nostr pubkey stays isolated.
            delivered.removeAll()
            vm.registerGeoDMGeohash("u4pru", for: aliceAccount)
            vm.notifyPrivateMessage(from: "Alice#geo", message: "geo clear", peerID: aliceAccount, isCatchUp: false)
            #expect(delivered.count == 1)
            #expect(delivered[0].content.title.contains("Alice#geo"))
            #expect(delivered[0].content.body == "geo clear")

            // 2. Peer linked ONLY via `nostrKeyMapping` on resolved 64-hex Noise key (no favorite, route, or group).
            let bobNoiseKey = TestHelpers.generateRandomData(length: 32)
            let bobStable = PeerID(hexData: bobNoiseKey)
            let bobShort = PeerID(publicKey: bobNoiseKey)
            let bobNostr = try NostrIdentity.generate()
            let bobAccount = PeerID(nostr_: bobNostr.publicKeyHex)
            identityManager.upsertCryptographicIdentity(
                fingerprint: bobNoiseKey.sha256Fingerprint(),
                noisePublicKey: bobNoiseKey,
                signingPublicKey: nil,
                claimedNickname: "Bob"
            )
            vm.registerNostrKeyMapping(bobNostr.publicKeyHex, for: bobStable)

            // Non-ephemeral timers on unrelated chats keep Bob unredacted before `.ephemeral` is set.
            delivered.removeAll()
            vm.setDisappearingTimer(.hours24, for: settlePeer)
            vm.notifyPrivateMessage(from: "Bob", message: "bob baseline", peerID: bobShort, isCatchUp: false)
            #expect(delivered.count == 1)
            #expect(delivered[0].content.title.contains("Bob"))
            #expect(delivered[0].content.body == "bob baseline")

            // `.ephemeral` on account DM redacts 16-hex short ID via resolved 64-hex `nostrKeyMapping`.
            delivered.removeAll()
            vm.setDisappearingTimer(.ephemeral, for: bobAccount)
            vm.notifyPrivateMessage(from: "Bob", message: "mapped short secret", peerID: bobShort, isCatchUp: false)
            #expect(delivered.count == 1)
            #expect(!delivered[0].content.title.contains("Bob"))
            #expect(!delivered[0].content.body.contains("mapped short secret"))

            // `.ephemeral` on 64-hex stable key redacts account DM via `nostrKeyMapping` without favorite/route/group.
            delivered.removeAll()
            vm.setDisappearingTimer(.off, for: bobAccount)
            vm.setDisappearingTimer(.ephemeral, for: bobStable)
            vm.registerNostrKeyMapping(bobNostr.publicKeyHex, for: bobAccount)
            vm.notifyPrivateMessage(from: "Bob", message: "mapped account secret", peerID: bobAccount, isCatchUp: false)
            #expect(delivered.count == 1)
            #expect(!delivered[0].content.title.contains("Bob"))
            #expect(!delivered[0].content.body.contains("mapped account secret"))

            // `.ephemeral` on 16-hex short ID also redacts account DM via resolved 64-hex `nostrKeyMapping`.
            delivered.removeAll()
            vm.setDisappearingTimer(.off, for: bobStable)
            vm.setDisappearingTimer(.ephemeral, for: bobShort)
            vm.notifyPrivateMessage(from: "Bob", message: "short-to-mapped-account secret", peerID: bobAccount, isCatchUp: false)
            #expect(delivered.count == 1)
            #expect(!delivered[0].content.title.contains("Bob"))
            #expect(!delivered[0].content.body.contains("short-to-mapped-account secret"))
        }
    }

    @Test("Pending push-handoff DELIVERED ACK persists across restarts, skips ephemeral chats, and clears after replay")
    func pushHandoffPendingDeliveryAckSurvivesRestartAndClearsAfterReplay() async throws {
        // Cleanup resets the process-wide ACK queue. Reserve it for the
        // entire replay so we cannot cancel another fixture's pending ACK.
        try await SharedStateTestGate.shared.withExclusiveAccess {
            try await verifyPushHandoffReplay()
        }
    }

    private func verifyPushHandoffReplay() async throws {
        let keychain = MockKeychain()
        let (vm1, _, url, d1, s1) = makeViewModel(keychain: keychain)
        defer {
            NostrTransport.sharedAckPacer.resetForPanic()
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            d1.removePersistentDomain(forName: s1)
        }
        PrivacyModeSettings.setSendReadReceipts(false, in: d1)
        let vm1Ready = await TestHelpers.waitUntil(
            { !vm1.encryptedHistoryStore.isLoadInFlight },
            timeout: TestConstants.settleTimeout
        )
        #expect(vm1Ready)

        let sender = try NostrIdentity.generate()
        let ephemeralSender = try NostrIdentity.generate()
        let recipientIdentity = try NostrIdentity.generate()
        let peerID = PeerID(nostr_: sender.publicKeyHex)
        let ephemeralPeerID = PeerID(nostr_: ephemeralSender.publicKeyHex)
        let now = Date()

        // Ephemeral chat must never leak pending push-handoff ACK IDs to disk.
        vm1.encryptedHistoryStore.setTimer(.ephemeral, for: ephemeralPeerID)
        _ = vm1.ingestPushDecryptedBitChatMessage(
            messageID: "push-ephemeral-1",
            content: "ram only",
            senderPubkeyHex: ephemeralSender.publicKeyHex,
            peerID: ephemeralPeerID,
            timestamp: now,
            isLegacyV2: false,
            markAsRead: false
        )
        // Normal persisted chat pre-inserts a push-decrypted message before relays connect.
        _ = vm1.ingestPushDecryptedBitChatMessage(
            messageID: "push-restart-1",
            content: "arrived via push",
            senderPubkeyHex: sender.publicKeyHex,
            peerID: peerID,
            timestamp: now,
            isLegacyV2: false,
            markAsRead: false
        )
        #expect(vm1.pendingPushHandoffAckIDs == ["push-ephemeral-1", "push-restart-1"])

        // App exits before Nostr relays reconnect.
        vm1.flushPersistedPrivateHistorySynchronously()
        let sealed = try #require(vm1.encryptedHistoryStore.load())
        #expect(sealed.pendingPushHandoffAckIDs == ["push-restart-1"])

        // Legacy v1 snapshots without `pendingPushHandoffAckIDs` decode cleanly as empty.
        var jsonObject = try #require(
            JSONSerialization.jsonObject(with: try JSONEncoder().encode(sealed)) as? [String: Any]
        )
        jsonObject.removeValue(forKey: "pendingPushHandoffAckIDs")
        let legacyData = try JSONSerialization.data(withJSONObject: jsonObject)
        let decodedLegacy = try JSONDecoder().decode(EncryptedHistoryStore.Snapshot.self, from: legacyData)
        #expect(decodedLegacy.pendingPushHandoffAckIDs.isEmpty)

        // Cold restart: vm2 restores both the message and its pending DELIVERED ACK marker.
        let (vm2, _, _, d2, s2) = makeViewModel(keychain: keychain, historyURL: url)
        defer { d2.removePersistentDomain(forName: s2) }
        PrivacyModeSettings.setSendReadReceipts(false, in: d2)
        let vm2Restored = await TestHelpers.waitUntil(
            {
                !vm2.encryptedHistoryStore.isLoadInFlight
                    && vm2.conversations.conversationsByID[.directPeer(peerID)]?.messages.map(\.id) == ["push-restart-1"]
            },
            timeout: TestConstants.settleTimeout
        )
        #expect(vm2Restored)
        #expect(vm2.pendingPushHandoffAckIDs == ["push-restart-1"])
        // Periodic plain-thread read-receipt pruning must NOT drop live `nostr_` pending push ACKs.
        _ = vm2.pruneSentReadReceipts(keeping: vm2.conversations.directMessageIDs())
        #expect(vm2.pendingPushHandoffAckIDs == ["push-restart-1"])

        // Relay replay arrives on vm2 with read receipts disabled: must emit DELIVERED once
        // without duplicating the bubble, and clear the persisted pending ACK marker.
        let connectedGeoAckTransport = NostrTransport(
            keychain: keychain,
            idBridge: vm2.idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { recipientIdentity },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { _, completion in completion(true) },
                scheduleAfter: { _, action in action() },
                relayConnectivity: { Just(true).eraseToAnyPublisher() }
            )
        )
        vm2.configureNostrAckCallbacks(on: connectedGeoAckTransport)
        vm2.geohashNostrTransportStorage = connectedGeoAckTransport
        let packet = PrivateMessagePacket(messageID: "push-restart-1", content: "arrived via push")
        let payload = NoisePayload(type: .privateMessage, data: try #require(packet.encode()))
        vm2.privateConversationCoordinator.handlePrivateMessage(
            payload,
            senderPubkey: sender.publicKeyHex,
            convKey: peerID,
            id: recipientIdentity,
            messageTimestamp: now,
            isGeohashDM: false
        )
        #expect(vm2.conversations.conversationsByID[.directPeer(peerID)]?.messages.map(\.id) == ["push-restart-1"])
        #expect(vm2.hasSentGeoDeliveryAck("push-restart-1", fromIdentity: recipientIdentity.publicKeyHex))
        #expect(vm2.pendingPushHandoffAckIDs.isEmpty)

        // Flush after replay and restart again: vm3 must NOT re-emit a redundant DELIVERED ACK.
        vm2.flushPersistedPrivateHistorySynchronously()
        #expect(vm2.encryptedHistoryStore.load()?.pendingPushHandoffAckIDs == [])

        let (vm3, _, _, d3, s3) = makeViewModel(keychain: keychain, historyURL: url)
        defer { d3.removePersistentDomain(forName: s3) }
        PrivacyModeSettings.setSendReadReceipts(false, in: d3)
        let vm3Restored = await TestHelpers.waitUntil(
            {
                !vm3.encryptedHistoryStore.isLoadInFlight
                    && vm3.conversations.conversationsByID[.directPeer(peerID)]?.messages.map(\.id) == ["push-restart-1"]
            },
            timeout: TestConstants.settleTimeout
        )
        #expect(vm3Restored)
        #expect(vm3.pendingPushHandoffAckIDs.isEmpty)

        vm3.privateConversationCoordinator.handlePrivateMessage(
            payload,
            senderPubkey: sender.publicKeyHex,
            convKey: peerID,
            id: recipientIdentity,
            messageTimestamp: now,
            isGeohashDM: false
        )
        #expect(!vm3.hasSentGeoDeliveryAck("push-restart-1", fromIdentity: recipientIdentity.publicKeyHex))

        // Restore skips any ID already ACKed in-session, and panic clear wipes pending IDs.
        _ = vm3.markGeoDeliveryAckSent("push-restart-1", fromIdentity: recipientIdentity.publicKeyHex)
        vm3.restorePendingPushHandoffAcks(["push-restart-1"], validMessageIDs: ["push-restart-1"])
        #expect(vm3.pendingPushHandoffAckIDs.isEmpty)
        vm3.recordPendingPushHandoffAck("push-panic-1")
        #expect(vm3.pendingPushHandoffAckIDs == ["push-panic-1"])
        vm3.clearGeoDeliveryAcksForPanic()
        #expect(vm3.pendingPushHandoffAckIDs.isEmpty)
    }

    @Test("markPrivateMessagesAsRead and pruneAllExpiredPrivateMessages resolve disappearing timer across unconsolidated peer aliases")
    func disappearingTimerAppliesAcrossUnconsolidatedPeerAliasesBeforeReadReceipts() async throws {
        let (vm, keychain, url, defaults, suiteName) = makeViewModel()
        defer {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            defaults.removePersistentDomain(forName: suiteName)
        }
        let vmReady = await TestHelpers.waitUntil(
            { !vm.encryptedHistoryStore.isLoadInFlight },
            timeout: TestConstants.settleTimeout
        )
        #expect(vmReady)
        let transport = try #require(vm.meshService as? MockTransport)

        let noiseKey = Data(repeating: 0x33, count: 32)
        let stablePeer = PeerID(hexData: noiseKey)
        let shortPeer = stablePeer.toShort()
        let nostrHex = String(repeating: "a", count: 64)
        let nostrAlias = PeerID(nostr_: nostrHex)

        _ = vm.nostrPeerRouteStore.upsert(
            noisePublicKey: noiseKey,
            nostrPubkey: nostrHex,
            nickname: "Alice"
        )
        vm.registerNostrKeyMapping(nostrHex, for: nostrAlias)
        transport.connectedPeers.insert(shortPeer)
        transport.connectedPeers.insert(stablePeer)

        // Set the 24h timer on the canonical Noise-key thread while unconsolidated
        // short/nostr alias buckets still hold raw `.off` timer entries.
        vm.encryptedHistoryStore.setTimer(.hours24, for: stablePeer)

        let now = Date()
        _ = vm.conversations.append(
            BitchatMessage(
                id: "expired-short-alias",
                sender: "Alice",
                content: "old ble msg",
                timestamp: now.addingTimeInterval(-(25 * 3_600)),
                isRelay: false,
                isPrivate: true,
                senderPeerID: shortPeer
            ),
            to: .directPeer(shortPeer)
        )
        _ = vm.conversations.append(
            BitchatMessage(
                id: "expired-nostr-alias",
                sender: "Alice",
                content: "old nostr msg",
                timestamp: now.addingTimeInterval(-(25 * 3_600)),
                isRelay: false,
                isPrivate: true,
                senderPeerID: nostrAlias
            ),
            to: .directPeer(nostrAlias)
        )
        _ = vm.conversations.append(
            BitchatMessage(
                id: "fresh-stable",
                sender: "Alice",
                content: "recent msg",
                timestamp: now.addingTimeInterval(-30),
                isRelay: false,
                isPrivate: true,
                senderPeerID: stablePeer
            ),
            to: .directPeer(stablePeer)
        )

        vm.setAppActive(true)
        vm.selectedPrivateChatPeer = stablePeer
        vm.markPrivateMessagesAsRead(from: stablePeer)

        #expect(vm.conversations.conversationsByID[.directPeer(shortPeer)]?.messages.isEmpty != false)
        #expect(vm.conversations.conversationsByID[.directPeer(nostrAlias)]?.messages.isEmpty != false)
        #expect(vm.conversations.conversationsByID[.directPeer(stablePeer)]?.messages.map(\.id) == ["fresh-stable"])
        #expect(transport.sentReadReceipts.map(\.receipt.originalMessageID) == ["fresh-stable"])

        // Displayed timer on linked short/nostr aliases must match the enforced `.hours24` timer,
        // and explicitly choosing `.days7` or `.off` ("Keep history") on an alias reconciles
        // the linked stable timer so subsequent sweeps do not re-apply `.hours24`.
        #expect(vm.disappearingTimer(for: shortPeer) == .hours24)
        #expect(vm.disappearingTimer(for: nostrAlias) == .hours24)

        let threeDayMsg = BitchatMessage(
            id: "three-day-short-alias",
            sender: "Alice",
            content: "3d old msg",
            timestamp: now.addingTimeInterval(-(3 * 24 * 3_600)),
            isRelay: false,
            isPrivate: true,
            senderPeerID: shortPeer
        )
        vm.setDisappearingTimer(.days7, for: shortPeer)
        #expect(vm.disappearingTimer(for: shortPeer) == .days7)
        #expect(vm.disappearingTimer(for: stablePeer) == .days7)
        #expect(vm.disappearingTimer(for: nostrAlias) == .days7)
        _ = vm.conversations.append(threeDayMsg, to: .directPeer(shortPeer))
        vm.pruneAllExpiredPrivateMessages(now: now)
        #expect(vm.conversations.conversationsByID[.directPeer(shortPeer)]?.messages.map(\.id) == ["three-day-short-alias"])

        let tenDayMsg = BitchatMessage(
            id: "ten-day-nostr-alias",
            sender: "Alice",
            content: "10d old msg",
            timestamp: now.addingTimeInterval(-(10 * 24 * 3_600)),
            isRelay: false,
            isPrivate: true,
            senderPeerID: nostrAlias
        )
        vm.setDisappearingTimer(.off, for: shortPeer)
        #expect(vm.disappearingTimer(for: shortPeer) == .off)
        #expect(vm.disappearingTimer(for: stablePeer) == .off)
        #expect(vm.disappearingTimer(for: nostrAlias) == .off)
        _ = vm.conversations.append(tenDayMsg, to: .directPeer(nostrAlias))
        vm.pruneAllExpiredPrivateMessages(now: now)
        #expect(vm.conversations.conversationsByID[.directPeer(nostrAlias)]?.messages.map(\.id) == ["ten-day-nostr-alias"])

        // Selecting `.ephemeral` on one alias must purge cached Blossom media across
        // unconsolidated sibling aliases (while leaving unrelated chats' cached media intact)
        // and never leak sibling buckets onto disk when building the encrypted snapshot.
        let isolatedCache = FileManager.default.temporaryDirectory
            .appendingPathComponent("cvm-alias-eph-blossom-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: isolatedCache) }

        try BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
            let (siblingDesc, siblingPlain) = try makeRemoteDescriptor(filename: "sibling-alias-ephemeral.jpg")
            let (unrelatedDesc, unrelatedPlain) = try makeRemoteDescriptor(filename: "unrelated-persisted.jpg")
            defer {
                BlossomMediaService.removeCachedDecryptedFile(for: siblingDesc)
                BlossomMediaService.removeCachedDecryptedFile(for: unrelatedDesc)
            }

            let unrelatedPeer = PeerID(str: "7788990011223344")
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "sibling-blossom-msg",
                    sender: "Alice",
                    content: try EncryptedRemoteMedia.encodeMarker(siblingDesc),
                    timestamp: now,
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: nostrAlias
                ),
                to: .directPeer(nostrAlias)
            )
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "unrelated-blossom-msg",
                    sender: "Bob",
                    content: try EncryptedRemoteMedia.encodeMarker(unrelatedDesc),
                    timestamp: now,
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: unrelatedPeer
                ),
                to: .directPeer(unrelatedPeer)
            )
            _ = try #require(BlossomMediaService.precacheDecryptedFile(plaintext: siblingPlain, descriptor: siblingDesc, defaults: defaults))
            _ = try #require(BlossomMediaService.precacheDecryptedFile(plaintext: unrelatedPlain, descriptor: unrelatedDesc, defaults: defaults))
            #expect(BlossomMediaService.cachedDecryptedFileURL(for: siblingDesc) != nil)
            #expect(BlossomMediaService.cachedDecryptedFileURL(for: unrelatedDesc) != nil)

            vm.setDisappearingTimer(.ephemeral, for: stablePeer)

            #expect(BlossomMediaService.cachedDecryptedFileURL(for: siblingDesc) == nil)
            #expect(BlossomMediaService.cachedDecryptedFileURL(for: unrelatedDesc) != nil)
        }

        let reader = EncryptedHistoryStore(
            keychain: keychain,
            fileURL: url,
            persistenceEnabledProvider: { true }
        )
        let snapshot = reader.load(now: now)
        #expect(snapshot?.messagesByPeerID[stablePeer.id] == nil)
        #expect(snapshot?.messagesByPeerID[shortPeer.id] == nil)
        #expect(snapshot?.messagesByPeerID[nostrAlias.id] == nil)
    }

    private func makeGeoDMTestViewModel(
        senderIdentity: NostrIdentity,
        allowNostr: OSAllocatedUnfairLock<Bool>,
        sentGeoRecipients: OSAllocatedUnfairLock<[String]>
    ) -> (vm: ChatViewModel, dmTransport: NostrTransport, cleanup: () -> Void) {
        let keychain = MockKeychain()
        let dmNostrTransport = NostrTransport(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { senderIdentity },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { _, completion in completion(true) },
                scheduleAfter: { _, _ in },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                peerInteropStore: NostrPeerInteropStore(),
                geohashForIdentity: { _ in nil }
            )
        )
        let geoNostrTransport = NostrTransport(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { senderIdentity },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { event, completion in
                    let recipient = event.tags.first(where: { $0.first == "p" && $0.count > 1 })?[1] ?? ""
                    sentGeoRecipients.withLock { $0.append(recipient) }
                    completion(true)
                },
                scheduleAfter: { _, _ in },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                peerInteropStore: NostrPeerInteropStore(),
                geohashForIdentity: { _ in "u4pru" }
            )
        )
        let (vm, _, url, defaults, suiteName) = makeViewModel(
            keychain: keychain,
            nostrTransport: dmNostrTransport,
            nostrActivationAllowed: { allowNostr.withLock { $0 } }
        )
        vm.geohashNostrTransportStorage = geoNostrTransport
        return (vm, dmNostrTransport, {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            defaults.removePersistentDomain(forName: suiteName)
        })
    }

    @Test("Blocking a geohash peer prunes queued GeoDMs across UI block, command block, and block notification")
    func pendingGeohashDMsPrunedAcrossBlockPaths() async throws {
        let senderIdentity = try NostrIdentity.generate()
        let blockUIRecipient = try NostrIdentity.generate()
        let blockCmdRecipient = try NostrIdentity.generate()
        let blockNotifRecipient = try NostrIdentity.generate()
        let allowedRecipient = try NostrIdentity.generate()

        let allowNostr = OSAllocatedUnfairLock(initialState: false)
        let sentGeoRecipients = OSAllocatedUnfairLock(initialState: [String]())
        let (vm, dmTransport, cleanup) = makeGeoDMTestViewModel(
            senderIdentity: senderIdentity,
            allowNostr: allowNostr,
            sentGeoRecipients: sentGeoRecipients
        )
        defer { cleanup() }

        let relayReady = await TestHelpers.waitUntil(
            { dmTransport.hasConnectedDMRelay },
            timeout: TestConstants.settleTimeout
        )
        #expect(relayReady)

        let uiPeer = PeerID(nostr_: blockUIRecipient.publicKeyHex)
        let cmdPeer = PeerID(nostr_: blockCmdRecipient.publicKeyHex)
        let notifPeer = PeerID(nostr_: blockNotifRecipient.publicKeyHex)
        let allowedPeer = PeerID(nostr_: allowedRecipient.publicKeyHex)
        for (peer, recipient) in [
            (uiPeer, blockUIRecipient),
            (cmdPeer, blockCmdRecipient),
            (notifPeer, blockNotifRecipient),
            (allowedPeer, allowedRecipient)
        ] {
            vm.registerGeoDMGeohash("u4pru", for: peer)
            vm.registerNostrKeyMapping(recipient.publicKeyHex, for: peer)
            vm.sendGeohashDM("queued", to: peer)
        }
        #expect(sentGeoRecipients.withLock { $0 }.isEmpty)
        let notifMsgID = try #require(vm.conversations.conversationsByID[.directPeer(notifPeer)]?.messages.first?.id)

        // 1. UI block via blockGeohashUser -> unblocking before reconnect must not resurrect.
        vm.blockGeohashUser(pubkeyHexLowercased: blockUIRecipient.publicKeyHex, displayName: "ui-blocked")
        vm.unblockGeohashUser(pubkeyHexLowercased: blockUIRecipient.publicKeyHex, displayName: "ui-blocked")

        // 2. `/block` path via geohashBlockListDidChange -> unblocking before reconnect must not resurrect.
        vm.identityManager.setNostrBlocked(blockCmdRecipient.publicKeyHex, isBlocked: true)
        vm.geohashBlockListDidChange()
        vm.identityManager.setNostrBlocked(blockCmdRecipient.publicKeyHex, isBlocked: false)

        // 3. Feed / mesh-associated block notification path -> unblocking before reconnect must not resurrect.
        vm.identityManager.setNostrBlocked(blockNotifRecipient.publicKeyHex, isBlocked: true)
        NotificationCenter.default.post(name: SecureIdentityStateManager.blockedUsersDidChangeNotification, object: nil)
        let notifPruned = await TestHelpers.waitUntil(
            {
                if case .failed = vm.conversations.deliveryStatus(forMessageID: notifMsgID) {
                    return true
                }
                return false
            },
            timeout: TestConstants.settleTimeout
        )
        #expect(notifPruned)
        vm.identityManager.setNostrBlocked(blockNotifRecipient.publicKeyHex, isBlocked: false)

        // Reconnect relays and flush: only the unblocked peer's GeoDM is sent.
        allowNostr.withLock { $0 = true }
        vm.privateConversationCoordinator.flushPendingGeohashDMs()
        let flushed = await TestHelpers.waitUntil(
            { sentGeoRecipients.withLock { $0.count } == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(flushed)
        #expect(sentGeoRecipients.withLock { $0 } == [allowedRecipient.publicKeyHex])
    }

    @Test("Clearing or deleting a GeoDM conversation discards its queued GeoDMs across /clear, clearHistory, and inbox delete")
    func pendingGeohashDMsDiscardedAcrossClearAndDeletePaths() async throws {
        let senderIdentity = try NostrIdentity.generate()
        let slashClearRecipient = try NostrIdentity.generate()
        let sheetClearRecipient = try NostrIdentity.generate()
        let inboxDeleteRecipient = try NostrIdentity.generate()
        let survivingRecipient = try NostrIdentity.generate()

        let allowNostr = OSAllocatedUnfairLock(initialState: false)
        let sentGeoRecipients = OSAllocatedUnfairLock(initialState: [String]())
        let (vm, dmTransport, cleanup) = makeGeoDMTestViewModel(
            senderIdentity: senderIdentity,
            allowNostr: allowNostr,
            sentGeoRecipients: sentGeoRecipients
        )
        defer { cleanup() }

        let relayReady = await TestHelpers.waitUntil(
            { dmTransport.hasConnectedDMRelay && !vm.encryptedHistoryStore.isLoadInFlight },
            timeout: TestConstants.settleTimeout
        )
        #expect(relayReady)

        let slashClearPeer = PeerID(nostr_: slashClearRecipient.publicKeyHex)
        let sheetClearPeer = PeerID(nostr_: sheetClearRecipient.publicKeyHex)
        let inboxDeletePeer = PeerID(nostr_: inboxDeleteRecipient.publicKeyHex)
        let survivingPeer = PeerID(nostr_: survivingRecipient.publicKeyHex)
        for (peer, recipient) in [
            (slashClearPeer, slashClearRecipient),
            (sheetClearPeer, sheetClearRecipient),
            (inboxDeletePeer, inboxDeleteRecipient),
            (survivingPeer, survivingRecipient)
        ] {
            vm.registerGeoDMGeohash("u4pru", for: peer)
            vm.registerNostrKeyMapping(recipient.publicKeyHex, for: peer)
            vm.sendGeohashDM("queued", to: peer)
        }
        #expect(sentGeoRecipients.withLock { $0 }.isEmpty)

        // 1. `/clear` path
        vm.clearPrivateChat(slashClearPeer)
        // 2. Contact detail "Clear Chat"
        #expect(PrivateConversationModel(chatViewModel: vm, conversations: vm.conversations).clearHistory(for: sheetClearPeer))
        // 3. Inbox swipe delete
        vm.deleteInboxConversation(peerID: inboxDeletePeer, pinKey: inboxDeletePeer.id, isGroup: false)

        allowNostr.withLock { $0 = true }
        vm.privateConversationCoordinator.flushPendingGeohashDMs()
        let flushed = await TestHelpers.waitUntil(
            { sentGeoRecipients.withLock { $0.count } == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(flushed)
        #expect(sentGeoRecipients.withLock { $0 } == [survivingRecipient.publicKeyHex])
    }

    private func makeClearChatTempDir(_ prefix: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    }

    private func makePrivateTestMessage(
        _ id: String, _ content: String? = nil, from sender: PeerID, timestamp: Date = Date(), status: DeliveryStatus? = nil
    ) -> BitchatMessage {
        BitchatMessage(
            id: id, sender: "Peer", content: content ?? id, timestamp: timestamp,
            isRelay: false, isPrivate: true, senderPeerID: sender, deliveryStatus: status
        )
    }

    private func makeFailingHistoryStore(
        in root: URL, name: String = "unavailable.enc",
        readData: @escaping @Sendable (URL) throws -> Data = { _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)) }
    ) -> EncryptedHistoryStore {
        EncryptedHistoryStore(keychain: MockKeychain(), persistsToDisk: true, fileURL: root.appendingPathComponent(name), persistenceEnabledProvider: { true }, readData: readData)
    }

    @Test("Clear Chat in Contact Info deletes media, drops unsent outbox entries, keeps shared copies, and saves the cleared chat")
    func contactInfoClearChatDeletesMediaAndSavesClearedChat() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let root = makeClearChatTempDir("cvm-contact-clear")
            let outgoing = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .appendingPathComponent("files/images/outgoing", isDirectory: true)
            try FileManager.default.createDirectory(at: outgoing, withIntermediateDirectories: true)
            let sentImage = outgoing.appendingPathComponent("clear-sent-\(UUID().uuidString).jpg")
            let sharedImage = outgoing.appendingPathComponent("clear-shared-\(UUID().uuidString).jpg")
            defer { [root, sentImage, sharedImage].forEach { try? FileManager.default.removeItem(at: $0) } }
            for url in [sentImage, sharedImage] { try Data([1]).write(to: url) }
            func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

            try BlossomMediaCacheTestScope.$directoryOverride.withValue(root.appendingPathComponent("cache")) {
                let (keychain, historyURL) = (MockKeychain(), root.appendingPathComponent("history.enc"))
                let (vm, _, _, defaults, suiteName) = makeViewModel(keychain: keychain, historyURL: historyURL)
                defer { defaults.removePersistentDomain(forName: suiteName) }
                let (internetImage, plaintext) = try makeRemoteDescriptor(filename: "internet.jpg")
                _ = try #require(BlossomMediaService.precacheDecryptedFile(plaintext: plaintext, descriptor: internetImage, defaults: defaults))

                let transport = try #require(vm.meshService as? MockTransport)
                transport.deferDeletedPrivateMediaPersistence = true
                let (peer, otherPeer) = (PeerID(str: String(repeating: "1", count: 64)), PeerID(str: String(repeating: "2", count: 64)))
                let receivedID = "media-\(String(repeating: "a", count: 32))"
                let shared = makePrivateTestMessage("shared", "[image] \(sharedImage.lastPathComponent)", from: vm.myPeerID)
                let unsentRefused = makePrivateTestMessage("unsent-refused", "stays on refusal", from: vm.myPeerID)
                let unsentCleared = makePrivateTestMessage("unsent-cleared", "dropped on clear", from: vm.myPeerID)
                vm.seedPrivateChat([
                    shared, unsentRefused, unsentCleared,
                    makePrivateTestMessage(receivedID, "[image] received.jpg", from: peer),
                    makePrivateTestMessage("internet", try EncryptedRemoteMedia.encodeMarker(internetImage), from: peer),
                    makePrivateTestMessage("sent", "[image] \(sentImage.lastPathComponent)", from: vm.myPeerID, status: .sending)
                ], for: peer)
                vm.seedPrivateChat([shared], for: otherPeer)
                vm.registerTransfer(transferId: "sending", messageID: "sent")
                for (id, body) in [(unsentRefused.id, unsentRefused.content), (unsentCleared.id, unsentCleared.content), (shared.id, shared.content), ("sent", "[image] \(sentImage.lastPathComponent)")] {
                    vm.messageRouter.sendPrivate(body, to: peer, recipientNickname: "Peer", messageID: id)
                }
                vm.messageRouter.sendPrivate(shared.content, to: otherPeer, recipientNickname: "Other", messageID: shared.id)
                vm.flushPersistedPrivateHistorySynchronously()

                let model = PrivateConversationModel(chatViewModel: vm, conversations: vm.conversations)
                #expect(model.clearHistory(for: peer))
                transport.resolveNextDeletedPrivateMediaPersistence(false)
                #expect(vm.privateMessages(for: peer).contains(where: { $0.id == unsentRefused.id }) && vm.messageRouter.markDelivered(unsentRefused.id, for: [peer]) && exists(sentImage))

                #expect(model.clearHistory(for: peer))
                transport.resolveNextDeletedPrivateMediaPersistence(true)
                #expect(transport.cancelledTransfers == ["sending"] && transport.deletedPrivateMediaRelativePaths.last == [receivedID: "images/incoming/received.jpg"])
                #expect(vm.privateMessages(for: peer).isEmpty && !exists(sentImage) && BlossomMediaService.cachedDecryptedFileURL(for: internetImage) == nil)
                for id in [unsentCleared.id, "sent", shared.id] { #expect(!vm.messageRouter.markDelivered(id, for: [peer])) }
                #expect(vm.messageRouter.markDelivered(shared.id, for: [otherPeer]) && vm.privateMessages(for: otherPeer).map(\.id) == ["shared"] && exists(sharedImage))

                let (reloaded, _, _, defaults2, suiteName2) = makeViewModel(keychain: keychain, historyURL: historyURL)
                defer { defaults2.removePersistentDomain(forName: suiteName2) }
                reloaded.completeInitialPrivateHistoryRestoreSynchronouslyIfNeeded()
                #expect(reloaded.privateMessages(for: peer).isEmpty && reloaded.privateMessages(for: otherPeer).map(\.id) == ["shared"])
            }
        }
    }

    @Test("Clear Chat guards loading/unavailable history, flushes Contact Info synchronously, and allows RAM-only mode")
    func clearChatGuardsHistoryLoadFlushPolicyAndAllowsRamOnly() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let root = makeClearChatTempDir("cvm-clear-guards")
            defer { try? FileManager.default.removeItem(at: root) }
            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(root.appendingPathComponent("cache")) {
                let (peer, peerB, survivingPeer, emptyPeer) = (
                    PeerID(str: String(repeating: "3", count: 64)), PeerID(str: String(repeating: "6", count: 64)),
                    PeerID(str: String(repeating: "8", count: 64)), PeerID(str: String(repeating: "7", count: 64))
                )
                let (keychain, historyURL, now) = (MockKeychain(), root.appendingPathComponent("history.enc"), Date())

                let expectedRefusal = String(
                    localized: "content.clear.history_unavailable",
                    defaultValue: "Cannot clear chat while saved history is loading or unavailable."
                )

                // 1. In-flight load blocks both Contact Info and /clear without mutating rows, then recovers.
                let releaseLoad = DispatchSemaphore(value: 0)
                let loadingStore = makeFailingHistoryStore(in: root, name: "loading.enc") { _ in releaseLoad.wait(); throw CocoaError(.fileReadNoSuchFile) }
                let (loadingVM, _, _, d1, s1) = makeViewModel(encryptedHistoryStore: loadingStore)
                defer { d1.removePersistentDomain(forName: s1); releaseLoad.signal() }
                loadingVM.seedPrivateChat([makePrivateTestMessage("live-0", from: peer, timestamp: now)], for: peer)
                loadingVM.selectedPrivateChatPeer = peer
                let loadingModel = PrivateConversationModel(chatViewModel: loadingVM, conversations: loadingVM.conversations)
                #expect(loadingStore.isLoadInFlight && !loadingModel.canClearHistory && !loadingModel.clearHistory(for: peer))
                loadingVM.handleCommand("/clear")
                let loadingMessages = loadingVM.privateMessages(for: peer)
                #expect(loadingMessages.count == 2 && loadingMessages.first?.id == "live-0")
                #expect(loadingMessages.last?.sender == "system" && loadingMessages.last?.content == expectedRefusal)
                releaseLoad.signal()
                #expect(await TestHelpers.waitUntil({ !loadingStore.isLoadInFlight }, timeout: TestConstants.settleTimeout))
                #expect(loadingModel.canClearHistory)

                // 2. Unavailable history blocks clear; RAM-only mode still clears rows and remote cache.
                let unavailableStore = makeFailingHistoryStore(in: root)
                let (unavailableVM, _, _, d2, s2) = makeViewModel(encryptedHistoryStore: unavailableStore)
                defer { d2.removePersistentDomain(forName: s2) }
                #expect(await TestHelpers.waitUntil({ !unavailableStore.isLoadInFlight }, timeout: TestConstants.settleTimeout))
                unavailableVM.seedPrivateChat([makePrivateTestMessage("disk-0", from: peer, timestamp: now)], for: peer)
                unavailableVM.selectedPrivateChatPeer = peer
                let unavailableModel = PrivateConversationModel(chatViewModel: unavailableVM, conversations: unavailableVM.conversations)
                #expect(unavailableStore.isLoadUnavailable && !unavailableModel.canClearHistory && !unavailableModel.clearHistory(for: peer))
                unavailableVM.handleCommand("/clear")
                let unavailableMessages = unavailableVM.privateMessages(for: peer)
                #expect(unavailableMessages.count == 2 && unavailableMessages.first?.id == "disk-0")
                #expect(unavailableMessages.last?.sender == "system" && unavailableMessages.last?.content == expectedRefusal)

                let (ramImage, ramPlaintext) = try makeRemoteDescriptor(filename: "ram-only.jpg")
                let ramStore = EncryptedHistoryStore(keychain: MockKeychain(), persistsToDisk: false, fileURL: nil, persistenceEnabledProvider: { false })
                let (ramVM, _, _, d3, s3) = makeViewModel(encryptedHistoryStore: ramStore)
                defer { d3.removePersistentDomain(forName: s3) }
                _ = try #require(BlossomMediaService.precacheDecryptedFile(plaintext: ramPlaintext, descriptor: ramImage, defaults: d3))
                ramVM.seedPrivateChat([makePrivateTestMessage("ram-msg", try EncryptedRemoteMedia.encodeMarker(ramImage), from: peer, timestamp: now)], for: peer)
                let ramModel = PrivateConversationModel(chatViewModel: ramVM, conversations: ramVM.conversations)
                #expect(ramModel.canClearHistory && ramModel.clearHistory(for: peer) && ramVM.privateMessages(for: peer).isEmpty && BlossomMediaService.cachedDecryptedFileURL(for: ramImage) == nil)

                // 3. Contact Info flushes synchronously, /clear stays debounced, and empty clear does not flush.
                let (vm, _, _, d4, s4) = makeViewModel(keychain: keychain, historyURL: historyURL)
                defer { d4.removePersistentDomain(forName: s4) }
                vm.completeInitialPrivateHistoryRestoreSynchronouslyIfNeeded()
                for (id, target) in [("a1", peer), ("b1", peerB), ("s1", survivingPeer)] { vm.seedPrivateChat([makePrivateTestMessage(id, from: target, timestamp: now)], for: target) }
                vm.flushPersistedPrivateHistorySynchronously()
                let verifier = EncryptedHistoryStore(keychain: keychain, persistsToDisk: true, fileURL: historyURL, persistenceEnabledProvider: { true })
                vm.clearPrivateChat(peerB)
                let model = PrivateConversationModel(chatViewModel: vm, conversations: vm.conversations)
                let dirtyBeforeEmpty = vm.privateHistoryDirtyGeneration
                #expect(model.clearHistory(for: emptyPeer) && vm.historyPersistTask != nil && vm.privateHistoryDirtyGeneration == dirtyBeforeEmpty)
                let beforeContactClear = try #require(verifier.load())
                #expect(vm.privateMessages(for: peerB).isEmpty && beforeContactClear.messagesByPeerID[peerB.id]?.map(\.id) == ["b1"])
                #expect(model.clearHistory(for: peer) && vm.privateMessages(for: peer).isEmpty && vm.historyPersistTask == nil)
                let saved = try #require(verifier.load())
                #expect(saved.messagesByPeerID[peer.id] == nil && saved.messagesByPeerID[peerB.id] == nil && saved.messagesByPeerID[survivingPeer.id]?.map(\.id) == ["s1"])
            }
        }
    }

    @Test("Clear Chat retires cached offline and learned-route outbox aliases while keeping GeoDMs and surviving copies")
    func clearChatRetiresAliasOutboxEntriesWithoutAffectingUnrelatedClears() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let (vm, _, url, defaults, suiteName) = makeViewModel()
            defer { NostrPeerInteropStore.shared.resetForPanic(); try? FileManager.default.removeItem(at: url.deletingLastPathComponent()); defaults.removePersistentDomain(forName: suiteName) }
            vm.completeInitialPrivateHistoryRestoreSynchronouslyIfNeeded()
            let stableNoiseKey = Data(repeating: 0xaa, count: 32)
            let (stable, other) = (PeerID(hexData: stableNoiseKey), PeerID(str: String(repeating: "b", count: 64)))
            let short = stable.toShort()

            // 1. Cached-only offline short -> stable identity retires stable outbox while unrelated peer stays queued.
            vm.cacheStablePeerID(stable, for: short)
            let cachedQueued = makePrivateTestMessage("cached-queued", "drop stable", from: vm.myPeerID)
            vm.seedPrivateChat([cachedQueued], for: short)
            vm.messageRouter.sendPrivate(cachedQueued.content, to: stable, recipientNickname: "Peer", messageID: cachedQueued.id)
            vm.messageRouter.sendPrivate(cachedQueued.content, to: other, recipientNickname: "Other", messageID: cachedQueued.id)
            vm.clearPrivateChat(short)
            #expect(!vm.messageRouter.markDelivered(cachedQueued.id, for: [stable]) && vm.messageRouter.markDelivered(cachedQueued.id, for: [other]))

            // 2. Learned-route Nostr account DM retires while a location GeoDM stays isolated.
            let accountPubkey = String(repeating: "c", count: 64)
            let accountPeer = PeerID(nostr_: accountPubkey)
            let geoPeer = PeerID(nostr_: accountPubkey, geohash: "u4pru")
            vm.registerGeoDMGeohash("u4pru", for: geoPeer)
            let migrated = makePrivateTestMessage("nostr-migrated", "drop migrated", from: vm.myPeerID)
            NostrPeerInteropStore.shared.recordMode(.bitchatNIP44v2, forPubkeyHex: accountPubkey)
            vm.registerNostrKeyMapping(accountPubkey, for: accountPeer)
            vm.seedPrivateChat([migrated], for: accountPeer)
            vm.messageRouter.sendPrivate(migrated.content, to: accountPeer, recipientNickname: "Peer", messageID: migrated.id)
            vm.messageRouter.sendPrivate(migrated.content, to: geoPeer, recipientNickname: "Geo", messageID: migrated.id)
            vm.storeNostrPeerRoute(noiseKey: stableNoiseKey, nostrPubkey: accountPubkey, nickname: "Peer", authenticatedOverNoise: true)
            #expect(vm.privateMessages(for: accountPeer).isEmpty && vm.privateMessages(for: stable).map(\.id) == [migrated.id])
            vm.clearPrivateChat(stable)
            #expect(!vm.messageRouter.markDelivered(migrated.id, for: [accountPeer]) && vm.messageRouter.markDelivered(migrated.id, for: [geoPeer]))

            // 3. Surviving same-contact copy under a second alias stays queued while the cleared alias is retired.
            let sharedAlias = makePrivateTestMessage("shared-alias", "keep short copy", from: vm.myPeerID)
            vm.seedPrivateChat([sharedAlias], for: stable)
            vm.seedPrivateChat([sharedAlias], for: short)
            vm.messageRouter.sendPrivate(sharedAlias.content, to: stable, recipientNickname: "Peer", messageID: sharedAlias.id)
            vm.messageRouter.sendPrivate(sharedAlias.content, to: short, recipientNickname: "Peer", messageID: sharedAlias.id)
            vm.clearPrivateChat(stable)
            #expect(vm.privateMessages(for: stable).isEmpty && vm.privateMessages(for: short).map(\.id) == [sharedAlias.id])
            #expect(!vm.messageRouter.markDelivered(sharedAlias.id, for: [stable]) && vm.messageRouter.markDelivered(sharedAlias.id, for: [short]))
        }
    }

    @Test("Disappearing-message expiration discards queued offline GeoDMs before relay reconnect")
    func pendingGeohashDM_discardedWhenDisappearingMessageExpiresOffline() async throws {
        let senderIdentity = try NostrIdentity.generate()
        let expiredRecipient = try NostrIdentity.generate()
        let survivingRecipient = try NostrIdentity.generate()

        let allowNostr = OSAllocatedUnfairLock(initialState: false)
        let sentGeoRecipients = OSAllocatedUnfairLock(initialState: [String]())
        let (vm, dmTransport, cleanup) = makeGeoDMTestViewModel(
            senderIdentity: senderIdentity,
            allowNostr: allowNostr,
            sentGeoRecipients: sentGeoRecipients
        )
        defer { cleanup() }

        let relayReady = await TestHelpers.waitUntil(
            { dmTransport.hasConnectedDMRelay },
            timeout: TestConstants.settleTimeout
        )
        #expect(relayReady)

        let expiredPeer = PeerID(nostr_: expiredRecipient.publicKeyHex)
        let survivingPeer = PeerID(nostr_: survivingRecipient.publicKeyHex)
        for (peer, recipient) in [
            (expiredPeer, expiredRecipient),
            (survivingPeer, survivingRecipient)
        ] {
            vm.registerGeoDMGeohash("u4pru", for: peer)
            vm.registerNostrKeyMapping(recipient.publicKeyHex, for: peer)
            vm.sendGeohashDM("queued", to: peer)
        }
        #expect(sentGeoRecipients.withLock { $0 }.isEmpty)

        // Expire the message in `expiredPeer`'s thread via disappearing timer pruning
        // (`pruneAllExpiredPrivateMessages` uses a future reference date to force expiry
        // while `survivingPeer` remains `.off`).
        vm.setDisappearingTimer(.hours24, for: expiredPeer)
        vm.pruneAllExpiredPrivateMessages(now: Date().addingTimeInterval(25 * 3600))
        #expect(vm.privateMessages(for: expiredPeer).isEmpty)

        allowNostr.withLock { $0 = true }
        vm.privateConversationCoordinator.flushPendingGeohashDMs()
        let flushed = await TestHelpers.waitUntil(
            { sentGeoRecipients.withLock { $0.count } == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(flushed)
        #expect(sentGeoRecipients.withLock { $0 } == [survivingRecipient.publicKeyHex])
    }

    @Test("clearPersistedPrivateHistory wipes local BLE images, voice notes, receipts, and decoded cache without arming panic recovery")
    func clearPersistedPrivateHistoryWipesLocalBLEMediaAndReceipts() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let mediaRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("cvm-ble-media-wipe-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: mediaRoot) }

            let fileStore = BLEIncomingFileStore(
                baseDirectory: mediaRoot,
                persistenceEnabledProvider: { true }
            )
            let (vm, _, url, defaults, suiteName) = makeViewModel()
            defer {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                defaults.removePersistentDomain(forName: suiteName)
            }

            try LocalBLEMediaTestScope.$storeOverride.withValue(fileStore) {
                let incomingImage = try #require(fileStore.save(
                    data: TestImageFixtures.makeJPEG(width: 4, height: 4),
                    preferredName: "ble_in.jpg",
                    subdirectory: "images/incoming",
                    fallbackExtension: "jpg",
                    defaultPrefix: "img"
                ))
                let incomingVoice = try #require(fileStore.save(
                    data: Data([0x01, 0x02, 0x03]),
                    preferredName: "voice_in.m4a",
                    subdirectory: "voicenotes/incoming",
                    fallbackExtension: "m4a",
                    defaultPrefix: "voice"
                ))
                let outgoingDir = try BLEIncomingFileStore.createMediaDirectoryTree(
                    in: mediaRoot,
                    subdirectory: "images/outgoing"
                )
                let outgoingImage = outgoingDir.appendingPathComponent("ble_out.jpg")
                try TestImageFixtures.makeJPEG(width: 2, height: 2).write(to: outgoingImage, options: .atomic)
                let outgoingVoiceDir = try BLEIncomingFileStore.createMediaDirectoryTree(
                    in: mediaRoot,
                    subdirectory: "voicenotes/outgoing"
                )
                let outgoingVoice = outgoingVoiceDir.appendingPathComponent("voice_out.m4a")
                try Data([0x04, 0x05]).write(to: outgoingVoice, options: .atomic)

                defer { ImageDownsampler.purge(url: incomingImage) }

                let messageID = "media-00112233445566778899aabbccddeeff"
                #expect(fileStore.commitPrivateMediaFile(messageID: messageID, storedURL: incomingImage))
                #expect(
                    ImageDownsampler.loadDownsampledImage(
                        from: incomingImage,
                        maxPixelSize: ImageDownsampler.inlineMaxPixelSize
                    ) != nil
                )
                let ledgerURL = mediaRoot
                    .appendingPathComponent("files", isDirectory: true)
                    .appendingPathComponent(BLEPrivateMediaReceiptStore.ledgerFileName)
                #expect(FileManager.default.fileExists(atPath: ledgerURL.path))

                vm.clearPersistedPrivateHistory()

                for removedURL in [incomingImage, incomingVoice, outgoingImage, outgoingVoice, ledgerURL] {
                    #expect(!FileManager.default.fileExists(atPath: removedURL.path))
                }
                #expect(fileStore.privateMediaReceiptState(messageID: messageID) == .absent)
                #expect(
                    ImageDownsampler.cachedImage(
                        for: incomingImage,
                        maxPixelSize: ImageDownsampler.inlineMaxPixelSize
                    ) == nil
                )
                #expect(try !fileStore.isPanicRecoveryPending())
            }
        }
    }

    @Test("clearPersistedPrivateHistory joins in-flight outgoing image prep and stops active live voice bursts")
    func clearPersistedPrivateHistoryFencesImagePrepAndLiveVoice() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let mediaRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("cvm-fence-media-\(UUID().uuidString)", isDirectory: true)
            let sourceURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("cvm-source-\(UUID().uuidString).jpg")
            defer {
                try? FileManager.default.removeItem(at: mediaRoot)
                try? FileManager.default.removeItem(at: sourceURL)
            }
            try TestImageFixtures.makeJPEG(width: 4, height: 4).write(to: sourceURL, options: .atomic)

            let fileStore = BLEIncomingFileStore(
                baseDirectory: mediaRoot,
                persistenceEnabledProvider: { true }
            )
            let (vm, _, url, defaults, suiteName) = makeViewModel()
            defer {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                defaults.removePersistentDomain(forName: suiteName)
            }

            final class PrepGate: @unchecked Sendable {
                private let lock = NSLock()
                let started = DispatchSemaphore(value: 0)
                let release = DispatchSemaphore(value: 0)
                var finished = false
                let outputURL: URL

                init(outputURL: URL) {
                    self.outputURL = outputURL
                }

                var hasFinished: Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    return finished
                }

                func run() throws -> ChatPreparedImage {
                    started.signal()
                    release.wait()
                    let dir = outputURL.deletingLastPathComponent()
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let data = TestImageFixtures.makeJPEG(width: 2, height: 2)
                    try data.write(to: outputURL, options: .atomic)
                    lock.lock()
                    finished = true
                    lock.unlock()
                    let packet = BitchatFilePacket(
                        fileName: outputURL.lastPathComponent,
                        fileSize: UInt64(data.count),
                        mimeType: "image/jpeg",
                        content: data
                    )
                    return ChatPreparedImage(outputURL: outputURL, packet: packet)
                }
            }

            let outgoingDir = try BLEIncomingFileStore.createMediaDirectoryTree(
                in: mediaRoot,
                subdirectory: "images/outgoing"
            )
            let preparedOutputURL = outgoingDir.appendingPathComponent("image_inflight.jpg")
            let gate = PrepGate(outputURL: preparedOutputURL)

            vm.mediaTransferCoordinator = ChatMediaTransferCoordinator(
                context: vm,
                prepareImagePacket: { _ in try gate.run() }
            )
            let voiceCoordinator = ChatLiveVoiceCoordinator(
                context: vm,
                fileStore: fileStore,
                sweepsOnInit: false,
                asyncStartupSweep: false
            )
            voiceCoordinator.liveVoiceEnabled = { true }
            vm.liveVoiceCoordinator = voiceCoordinator

            try await LocalBLEMediaTestScope.$storeOverride.withValue(fileStore) {
                let burstID = Data(repeating: 0x33, count: VoiceBurstPacket.burstIDSize)
                let peer = PeerID(str: "1122334455667788")
                let startPacket = try #require(VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono)))
                let dataPacket = try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([Data(repeating: 0xAA, count: 16)])))
                voiceCoordinator.handleVoiceFramePayload(from: peer, payload: startPacket.encode(), timestamp: Date())
                voiceCoordinator.handleVoiceFramePayload(from: peer, payload: dataPacket.encode(), timestamp: Date())

                let incomingVoiceDir = try fileStore.incomingDirectory(subdirectory: "voicenotes/incoming")
                #expect(await TestHelpers.waitUntil({
                    let files = (try? FileManager.default.contentsOfDirectory(
                        at: incomingVoiceDir,
                        includingPropertiesForKeys: nil,
                        options: [.skipsHiddenFiles]
                    )) ?? []
                    return files.contains { $0.lastPathComponent.hasPrefix(BLEIncomingFileStore.liveCapturePrefix) }
                }))

                vm.mediaTransferCoordinator.sendImage(from: sourceURL)
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        gate.started.wait()
                        continuation.resume()
                    }
                }
                Thread.detachNewThread {
                    Thread.sleep(forTimeInterval: 0.02)
                    gate.release.signal()
                }

                vm.clearPersistedPrivateHistory()

                #expect(gate.hasFinished)
                #expect(!FileManager.default.fileExists(atPath: preparedOutputURL.path))
                let remainingLiveFiles = (try? FileManager.default.contentsOfDirectory(
                    at: incomingVoiceDir,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                )) ?? []
                #expect(remainingLiveFiles.isEmpty)
                #expect(vm.activePublicVoiceTalker == nil)
                #expect(vm.privateMessages(for: peer).isEmpty)

                await Task.yield()
                #expect(!vm.messages.contains { $0.content.contains("image_inflight.jpg") })
                #expect(!FileManager.default.fileExists(atPath: preparedOutputURL.path))
            }
        }
    }

    @Test("EncryptedHistoryStore.clearPersistedHistory crypto-shreds the Keychain key and rotates cleanly when Everyday Mode resumes")
    func encryptedHistoryStoreClearPersistedHistoryCryptoShredsAndRotatesKey() throws {
        let keychain = MockKeychain()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ehs-crypto-shred-\(UUID().uuidString)", isDirectory: true)
        let fileURL = dir.appendingPathComponent("private-chats.sealed")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        let peer = PeerID(str: "0102030405060708")
        let conversations = ConversationStore()
        _ = conversations.append(
            BitchatMessage(
                id: "shred-1",
                sender: "Alice",
                content: "stealth-shredded secret",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                senderPeerID: peer
            ),
            to: .directPeer(peer)
        )
        store.setTimer(.hours24, for: peer)
        store.save(from: conversations, nostrKeyMapping: [:], synchronous: true)

        let originalKeyData = try #require(keychain.getIdentityKey(forKey: "privateHistoryEncryptionKey"))
        let backupSealedBytes = try Data(contentsOf: fileURL)

        // Transition to Stealth Mode: deletes sealed file AND crypto-shreds Keychain key
        // while preserving in-memory timer configuration.
        store.clearPersistedHistory()

        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(keychain.getIdentityKey(forKey: "privateHistoryEncryptionKey") == nil)
        #expect(store.timer(for: peer) == .hours24)

        // Even if the old sealed file is restored from disk snapshots, it cannot be decrypted.
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try backupSealedBytes.write(to: fileURL, options: .atomic)
        #expect(store.load() == nil)

        // Resuming Everyday Mode mints a brand-new 256-bit key.
        let resumedConversations = ConversationStore()
        _ = resumedConversations.append(
            BitchatMessage(
                id: "resumed-1",
                sender: "Alice",
                content: "fresh key after stealth",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                senderPeerID: peer
            ),
            to: .directPeer(peer)
        )
        store.save(from: resumedConversations, nostrKeyMapping: [:], synchronous: true)

        let rotatedKeyData = try #require(keychain.getIdentityKey(forKey: "privateHistoryEncryptionKey"))
        #expect(rotatedKeyData.count == 32)
        #expect(rotatedKeyData != originalKeyData)

        let reloaded = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        let snapshot = try #require(reloaded.load())
        #expect(snapshot.messagesByPeerID[peer.id]?.map(\.content) == ["fresh key after stealth"])
    }

    @Test("A history file whose key is gone is removed, so new history is saved again", arguments: [true, false])
    func historyWithLostKeyDoesNotBlockLaterSaves(loadsSynchronously: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ehs-lost-key-\(UUID().uuidString)", isDirectory: true)
        let fileURL = dir.appendingPathComponent("private-chats.sealed")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keychain = MockKeychain()
        func makeStore() -> EncryptedHistoryStore {
            EncryptedHistoryStore(keychain: keychain, fileURL: fileURL, persistenceEnabledProvider: { true })
        }
        let peer = PeerID(str: "0102030405060708")
        func conversations(messageID: String) -> ConversationStore {
            let conversations = ConversationStore()
            _ = conversations.append(
                BitchatMessage(
                    id: messageID,
                    sender: "Alice",
                    content: messageID,
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peer
                ),
                to: .directPeer(peer)
            )
            return conversations
        }
        makeStore().save(from: conversations(messageID: "old"), nostrKeyMapping: [:], synchronous: true)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        #expect(keychain.deleteIdentityKey(forKey: "privateHistoryEncryptionKey"))

        let store = makeStore()
        if loadsSynchronously {
            #expect(store.load() == nil)
        } else {
            let (snapshot, isAuthoritative) = await withCheckedContinuation { continuation in
                store.loadAsyncWithOutcome { continuation.resume(returning: ($0, $1)) }
            }
            #expect(snapshot == nil)
            #expect(isAuthoritative)
        }
        #expect(!store.isLoadUnavailable)
        #expect(!store.hasPendingTimerLoad)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        store.save(from: conversations(messageID: "new"), nostrKeyMapping: [:], synchronous: true)
        let reloaded = try #require(makeStore().load())
        #expect(reloaded.messagesByPeerID[peer.id]?.map(\.id) == ["new"])
    }

    @Test("EncryptedHistoryStore binds explicit domain AAD on seal, migrates legacy empty-AAD files, and rejects wrong AAD")
    func encryptedHistoryStoreExplicitAADAndLegacyFallback() async throws {
        let keychain = MockKeychain()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ehs-aad-\(UUID().uuidString)", isDirectory: true)
        let fileURL = dir.appendingPathComponent("private-chats.sealed")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let peer = PeerID(str: "aabbccddeeff0011")
        let message = BitchatMessage(
            id: "aad-1",
            sender: "Alice",
            content: "domain-separated history",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            senderPeerID: peer
        )
        let conversations = ConversationStore()
        _ = conversations.append(message, to: .directPeer(peer))

        // 1. Current store seals with explicit domain-separated AAD (`bitchat.private-history.v1`).
        let writer = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        writer.save(from: conversations, nostrKeyMapping: [:], synchronous: true)

        let keyData = try #require(keychain.getIdentityKey(forKey: "privateHistoryEncryptionKey"))
        let key = SymmetricKey(data: keyData)
        let sealedBytes = try Data(contentsOf: fileURL)
        let sealedBox = try ChaChaPoly.SealedBox(combined: sealedBytes)

        // Opening without AAD must fail, proving explicit AAD is authenticated.
        #expect(throws: Error.self) {
            _ = try ChaChaPoly.open(sealedBox, using: key)
        }
        // Opening with the explicit domain AAD succeeds.
        let openedWithAAD = try ChaChaPoly.open(
            sealedBox,
            using: key,
            authenticating: Data("bitchat.private-history.v1".utf8)
        )
        let decodedDirect = try JSONDecoder().decode(EncryptedHistoryStore.Snapshot.self, from: openedWithAAD)
        #expect(decodedDirect.messagesByPeerID[peer.id]?.map(\.id) == ["aad-1"])

        // 2. Legacy file sealed WITHOUT AAD loads seamlessly via both sync `load()` and `loadAsync`.
        let legacySnapshot = EncryptedHistoryStore.Snapshot(
            messagesByPeerID: [peer.id: [message]]
        )
        let legacyPlaintext = try JSONEncoder().encode(legacySnapshot)
        let legacySealed = try ChaChaPoly.seal(legacyPlaintext, using: key)
        try legacySealed.combined.write(to: fileURL, options: .atomic)

        let syncLegacyReader = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        let syncLoaded = try #require(syncLegacyReader.load())
        #expect(syncLoaded.messagesByPeerID[peer.id]?.map(\.content) == ["domain-separated history"])

        let asyncLegacyReader = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        let asyncLoaded: EncryptedHistoryStore.Snapshot? = await withCheckedContinuation { continuation in
            asyncLegacyReader.loadAsync { snapshot in
                continuation.resume(returning: snapshot)
            }
        }
        #expect(asyncLoaded?.messagesByPeerID[peer.id]?.map(\.content) == ["domain-separated history"])

        // 3. Ciphertext sealed with a mismatched foreign AAD fails closed and sets `isLoadUnavailable`.
        let wrongAADSealed = try ChaChaPoly.seal(
            legacyPlaintext,
            using: key,
            authenticating: Data("bitchat.other-store.v1".utf8)
        )
        try wrongAADSealed.combined.write(to: fileURL, options: .atomic)

        let wrongAADReader = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        #expect(wrongAADReader.load() == nil)
        #expect(wrongAADReader.isLoadUnavailable)
    }

    @Test("EncryptedHistoryStore preserves corrupted ciphertext and corrupted JSON files without overwriting on subsequent save")
    func encryptedHistoryStoreCorruptFileProtectionPreservesDiskBytes() async throws {
        let keychain = MockKeychain()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ehs-corrupt-protect-\(UUID().uuidString)", isDirectory: true)
        let fileURL = dir.appendingPathComponent("private-chats.sealed")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Seed a valid encryption key in Keychain.
        let key = SymmetricKey(size: .bits256)
        let rawKey = key.withUnsafeBytes { Data($0) }
        #expect(keychain.saveIdentityKey(rawKey, forKey: "privateHistoryEncryptionKey"))

        let peer = PeerID(str: "1122334455667788")
        let liveConversations = ConversationStore()
        _ = liveConversations.append(
            BitchatMessage(
                id: "live-after-corrupt",
                sender: "Bob",
                content: "must not clobber corrupt disk file",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                senderPeerID: peer
            ),
            to: .directPeer(peer)
        )

        // 1. Corrupt ciphertext bytes (fails ChaChaPoly open) -> both sync and async mark unavailable and refuse overwrite.
        let corruptCiphertext = Data("corrupted-ciphertext-bytes-\(UUID().uuidString)".utf8)
        try corruptCiphertext.write(to: fileURL, options: .atomic)

        let syncStore = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        #expect(syncStore.load() == nil)
        #expect(syncStore.isLoadUnavailable)
        syncStore.save(from: liveConversations, nostrKeyMapping: [:], synchronous: true)
        #expect(try Data(contentsOf: fileURL) == corruptCiphertext)

        // 2. Valid ChaChaPoly envelope wrapping corrupt JSON (fails JSONDecoder) -> async load marks unavailable and refuses overwrite.
        let corruptJSONSealed = try ChaChaPoly.seal(
            Data("{not-valid-json".utf8),
            using: key,
            authenticating: Data("bitchat.private-history.v1".utf8)
        ).combined
        try corruptJSONSealed.write(to: fileURL, options: .atomic)

        let asyncStore = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        let (snapshot, shouldPrune): (EncryptedHistoryStore.Snapshot?, Bool) = await withCheckedContinuation { continuation in
            asyncStore.loadAsyncWithOutcome { snap, prune in
                continuation.resume(returning: (snap, prune))
            }
        }
        #expect(snapshot == nil)
        #expect(!shouldPrune)
        #expect(asyncStore.isLoadUnavailable)

        asyncStore.save(from: liveConversations, nostrKeyMapping: [:], synchronous: true)
        #expect(try Data(contentsOf: fileURL) == corruptJSONSealed)
    }
}

private actor AsyncSignalGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            if isOpen {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }
}
