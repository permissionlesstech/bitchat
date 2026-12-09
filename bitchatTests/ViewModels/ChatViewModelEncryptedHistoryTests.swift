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
        readReceiptsDefaults: UserDefaults? = nil,
        encryptedHistoryStore: EncryptedHistoryStore? = nil
    ) -> (ChatViewModel, MockKeychain, URL, UserDefaults, String) {
        let suiteName = "cvm-hist-\(UUID().uuidString)"
        let defaults = readReceiptsDefaults ?? UserDefaults(suiteName: suiteName)!
        let url = historyURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("cvm-hist-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("history.enc")
        let identityManager = MockIdentityManager(keychain)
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
            identityManager: identityManager,
            transport: transport,
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            readReceiptsDefaults: defaults,
            encryptedHistoryStore: historyStore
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

                // 2. History corrupt (.failed: invalid ciphertext bytes): isLoadUnavailable is false, must still NOT wipe cache.
                try FileManager.default.createDirectory(at: corruptHistoryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("not-valid-chacha-ciphertext".utf8).write(to: corruptHistoryURL, options: .atomic)
                let (vmCorrupt, _, _, dCorrupt, sCorrupt) = makeViewModel(historyURL: corruptHistoryURL)
                defer { dCorrupt.removePersistentDomain(forName: sCorrupt) }
                let settledCorrupt = await TestHelpers.waitUntil(
                    { !vmCorrupt.encryptedHistoryStore.isLoadInFlight },
                    timeout: TestConstants.settleTimeout
                )
                #expect(settledCorrupt)
                #expect(!vmCorrupt.encryptedHistoryStore.isLoadUnavailable)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: orphanDesc) != nil)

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
