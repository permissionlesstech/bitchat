//
// ChatViewModelEncryptedHistoryTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import Foundation
import Testing
@testable import bitchat

@Suite("ChatViewModel Encrypted History & Inbox Management Tests")
@MainActor
struct ChatViewModelEncryptedHistoryTests {

    private func makeViewModel(
        keychain: MockKeychain = MockKeychain(),
        historyURL: URL? = nil,
        readReceiptsDefaults: UserDefaults? = nil
    ) -> (ChatViewModel, MockKeychain, URL, UserDefaults, String) {
        let suiteName = "cvm-hist-\(UUID().uuidString)"
        let defaults = readReceiptsDefaults ?? UserDefaults(suiteName: suiteName)!
        let url = historyURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("cvm-hist-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("history.enc")
        let identityManager = MockIdentityManager(keychain)
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let transport = MockTransport()
        let historyStore = EncryptedHistoryStore(
            keychain: keychain,
            fileURL: url,
            persistenceEnabledProvider: { true }
        )
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            transport: transport,
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            readReceiptsDefaults: defaults,
            encryptedHistoryStore: historyStore
        )
        return (vm, keychain, url, defaults, suiteName)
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
        var selections: [PeerID?] = []
        let observation = vm.conversations.$selectedPrivatePeerID.sink { selections.append($0) }
        defer { observation.cancel() }

        vm.didReceiveTransportEvent(.peerDisconnected(short))

        #expect(selections == [short, stable])
        #expect(vm.disappearingTimer(for: stable) == .hours24)
        #expect(vm.disappearingTimer(for: short) == .off)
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
                FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: noiseKey)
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
        let peer = PeerID(nostr_: sender.publicKeyHex)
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
        // Cold-launch `loadAsync` defers saves until it settles, so flush until sealed on disk.
        #expect(await TestHelpers.waitUntil({
            vm1.flushPersistedPrivateHistorySynchronously()
            return FileManager.default.fileExists(atPath: url.path)
        }, timeout: TestConstants.settleTimeout))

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

    @Test("Thread read records survive a save and restore, and only for a thread that is saved")
    func threadReadRecordsRoundTripPerThread() async throws {
        let keychain = MockKeychain()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cvm-read-thread-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("history.enc")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let locationPeer = PeerID(nostr_: String(repeating: "a1", count: 32))
        let otherThread = PeerID(nostr_: String(repeating: "b2", count: 32))
        let (vm1, _, _, d1, s1) = makeViewModel(keychain: keychain, historyURL: url)
        defer { d1.removePersistentDomain(forName: s1) }
        vm1.registerGeoDMGeohash("u4pru", for: locationPeer)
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
        let location = PeerID(nostr_: String(repeating: "a1", count: 32))
        let account = PeerID(nostr_: String(repeating: "c3", count: 32))
        let mesh = PeerID(str: "0011223344556677")
        for peer in [location, account, mesh] {
            _ = vm.conversations.append(
                BitchatMessage(id: "same-id", sender: "alice", content: "hi", timestamp: Date(),
                               isRelay: false, isPrivate: true, senderPeerID: peer),
                to: .directPeer(peer)
            )
        }

        vm.deleteInboxConversation(peerID: location, pinKey: location.id, isGroup: false)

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
}
