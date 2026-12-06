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

    @Test("setInboxConversationUnread clears offline 16-hex and 64-hex aliases and persists to sealed history")
    func setInboxConversationUnreadSyncsOfflineAliasesAndPersists() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let keychain = MockKeychain()
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("cvm-alias-read-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent("private-chats.sealed")
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

            let (vm1, _, _, d1, s1) = makeViewModel(keychain: keychain, historyURL: url)
            defer { d1.removePersistentDomain(forName: s1) }

            let noiseKey = Data((0..<32).map { UInt8($0 &+ 0x11) })
            let fingerprint = noiseKey.sha256Fingerprint()
            let stablePeerID = PeerID(hexData: noiseKey)
            let shortPeerID = PeerID(publicKey: noiseKey)

            let otherNoiseKey = Data((0..<32).map { UInt8($0 &+ 0x55) })
            let otherShortPeerID = PeerID(publicKey: otherNoiseKey)
            let groupPeerID = PeerID(groupID: Data(repeating: 0x22, count: 16))
            let geoSender = try NostrIdentity.generate()
            let geoPeerID = PeerID(nostr_: geoSender.publicKeyHex)

            let now = Date()
            _ = vm1.conversations.append(
                BitchatMessage(
                    id: "ble-alias-1",
                    sender: "Alice",
                    content: "sent over BLE before disconnect",
                    timestamp: now.addingTimeInterval(-30),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: shortPeerID
                ),
                to: .directPeer(shortPeerID)
            )
            vm1.markPrivateChatUnread(shortPeerID)

            _ = vm1.conversations.append(
                BitchatMessage(
                    id: "other-ble-1",
                    sender: "Bob",
                    content: "unrelated peer message",
                    timestamp: now.addingTimeInterval(-20),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: otherShortPeerID
                ),
                to: .directPeer(otherShortPeerID)
            )
            vm1.markPrivateChatUnread(otherShortPeerID)

            _ = vm1.conversations.append(
                BitchatMessage(
                    id: "group-msg-1",
                    sender: "Carol",
                    content: "group message",
                    timestamp: now.addingTimeInterval(-15),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: otherShortPeerID
                ),
                to: .directPeer(groupPeerID)
            )
            vm1.markPrivateChatUnread(groupPeerID)

            vm1.registerGeoDMGeohash("u4pru", for: geoPeerID)
            _ = vm1.conversations.append(
                BitchatMessage(
                    id: "geo-msg-1",
                    sender: "Dave",
                    content: "geo message",
                    timestamp: now.addingTimeInterval(-10),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: geoPeerID
                ),
                to: .directPeer(geoPeerID)
            )
            vm1.markPrivateChatUnread(geoPeerID)

            #expect(vm1.getFingerprint(for: shortPeerID) == nil)
            #expect(vm1.getFingerprint(for: stablePeerID) == nil)

            // Wait for initial async history load to settle so synchronous flushes seal to disk.
            #expect(await TestHelpers.waitUntil({
                vm1.flushPersistedPrivateHistorySynchronously()
                return FileManager.default.fileExists(atPath: url.path)
            }, timeout: TestConstants.settleTimeout))

            // 1. Mark read via the 64-hex inbox row with pinKey == fingerprint: must clear the offline 16-hex alias.
            vm1.setInboxConversationUnread(false, for: stablePeerID, pinKey: fingerprint)
            #expect(!vm1.conversations.unreadConversations.contains(.directPeer(shortPeerID)))
            #expect(!vm1.conversations.unreadConversations.contains(.directPeer(stablePeerID)))
            #expect(vm1.conversations.unreadConversations.contains(.directPeer(otherShortPeerID)))
            #expect(vm1.conversations.unreadConversations.contains(.directPeer(groupPeerID)))
            #expect(vm1.conversations.unreadConversations.contains(.directPeer(geoPeerID)))

            // Reload sealed history from disk and verify the 16-hex alias is persisted as read.
            let (vm2, _, _, d2, s2) = makeViewModel(keychain: keychain, historyURL: url)
            defer { d2.removePersistentDomain(forName: s2) }
            #expect(await TestHelpers.waitUntil(
                { vm2.conversations.conversationsByID[.directPeer(shortPeerID)]?.messages.map(\.id) == ["ble-alias-1"] },
                timeout: TestConstants.settleTimeout
            ))
            #expect(!vm2.conversations.unreadConversations.contains(.directPeer(shortPeerID)))
            #expect(vm2.conversations.unreadConversations.contains(.directPeer(otherShortPeerID)))

            // 2. Non-favorite 64-hex peer (pinKey == peerID.id, getFingerprint == nil) also clears 16-hex alias.
            vm2.markPrivateChatUnread(shortPeerID)
            vm2.markPrivateChatUnread(stablePeerID)
            vm2.setInboxConversationUnread(false, for: stablePeerID, pinKey: stablePeerID.id)
            #expect(!vm2.conversations.unreadConversations.contains(.directPeer(shortPeerID)))
            #expect(!vm2.conversations.unreadConversations.contains(.directPeer(stablePeerID)))

            // 3. Marking unread via 64-hex inbox row flags that row and existing non-empty direct Noise aliases.
            vm2.setInboxConversationUnread(true, for: stablePeerID, pinKey: fingerprint)
            #expect(vm2.conversations.unreadConversations.contains(.directPeer(stablePeerID)))
            #expect(vm2.conversations.unreadConversations.contains(.directPeer(shortPeerID)))

            // 4. Reverse direction: offline 16-hex row (pinKey == shortPeerID.id) clears unread on 64-hex alias too,
            //    including when pinKey uses mixed/upper case or a mixed-case 64-hex fingerprint.
            _ = vm2.conversations.append(
                BitchatMessage(
                    id: "nostr-alias-1",
                    sender: "Alice",
                    content: "sent over Nostr",
                    timestamp: now.addingTimeInterval(-5),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: stablePeerID
                ),
                to: .directPeer(stablePeerID)
            )
            vm2.setInboxConversationUnread(false, for: shortPeerID, pinKey: shortPeerID.id.uppercased())
            #expect(!vm2.conversations.unreadConversations.contains(.directPeer(shortPeerID)))
            #expect(!vm2.conversations.unreadConversations.contains(.directPeer(stablePeerID)))

            vm2.markPrivateChatUnread(shortPeerID)
            vm2.markPrivateChatUnread(stablePeerID)
            vm2.setInboxConversationUnread(false, for: shortPeerID, pinKey: fingerprint.uppercased())
            #expect(!vm2.conversations.unreadConversations.contains(.directPeer(shortPeerID)))
            #expect(!vm2.conversations.unreadConversations.contains(.directPeer(stablePeerID)))

            // 5. Known mismatched fingerprint and synthetic prefixed IDs never match via 8-byte prefix fallback.
            let syntheticMeshPrefixed = PeerID(str: "mesh:" + stablePeerID.bare)
            let syntheticNoisePrefixed = PeerID(str: "noise:" + stablePeerID.bare)
            let collidingShort = PeerID(str: "0011223344556677")
            let collidingFingerprint = "0011223344556677" + String(repeating: "ab", count: 24)
            let anchorPeer = PeerID(str: "aabbccddeeff0011")
            if let mockTransport = vm2.meshService as? MockTransport {
                mockTransport.peerFingerprints[collidingShort] = otherNoiseKey.sha256Fingerprint()
            }
            vm2.markPrivateChatUnread(syntheticMeshPrefixed)
            vm2.markPrivateChatUnread(syntheticNoisePrefixed)
            vm2.markPrivateChatUnread(collidingShort)
            vm2.markPrivateChatUnread(shortPeerID)
            vm2.setInboxConversationUnread(false, for: stablePeerID, pinKey: fingerprint)
            #expect(!vm2.conversations.unreadConversations.contains(.directPeer(shortPeerID)))
            #expect(vm2.conversations.unreadConversations.contains(.directPeer(syntheticMeshPrefixed)))
            #expect(vm2.conversations.unreadConversations.contains(.directPeer(syntheticNoisePrefixed)))
            vm2.setInboxConversationUnread(false, for: shortPeerID, pinKey: shortPeerID.id)
            #expect(vm2.conversations.unreadConversations.contains(.directPeer(syntheticNoisePrefixed)))
            vm2.setInboxConversationUnread(false, for: anchorPeer, pinKey: collidingFingerprint)
            #expect(vm2.conversations.unreadConversations.contains(.directPeer(collidingShort)))

            // 6. Deleting an offline non-favorite shortPeerID with no targetFingerprint removes its 64-hex alias and canonical mute key too.
            _ = vm2.toggleConversationMute(for: stablePeerID)
            defer { InboxMutedChats.unmute(fingerprint) }
            #expect(InboxMutedChats.isMuted(fingerprint))
            vm2.deleteInboxConversation(peerID: shortPeerID, pinKey: shortPeerID.id, isGroup: false)
            #expect(vm2.conversations.conversationsByID[.directPeer(shortPeerID)] == nil)
            #expect(vm2.conversations.conversationsByID[.directPeer(stablePeerID)] == nil)
            #expect(!InboxMutedChats.isMuted(fingerprint))
        }
    }

    @Test("PeerListModel toggleUnread clears disconnected 16-hex BLE and linked nostr_ account aliases while isolating location GeoDMs")
    func peerListModelToggleUnreadClearsDisconnectedBLEAndAccountAliases() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let keychain = MockKeychain()
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("cvm-peerlist-read-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent("private-chats.sealed")
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

            let (vm, _, _, defaults, suiteName) = makeViewModel(keychain: keychain, historyURL: url)
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let noiseKey = Data((0..<32).map { UInt8($0 &+ 0x33) })
            let fingerprint = noiseKey.sha256Fingerprint()
            let stablePeerID = PeerID(hexData: noiseKey)
            let shortPeerID = PeerID(publicKey: noiseKey)
            let remoteNostr = try NostrIdentity.generate()
            let accountPeerID = PeerID(nostr_: remoteNostr.publicKeyHex)
            let locationGeoSender = try NostrIdentity.generate()
            let locationGeoPeerID = PeerID(nostr_: locationGeoSender.publicKeyHex)

            vm.nostrPeerRouteStore.upsert(
                noisePublicKey: noiseKey,
                nostrPubkey: remoteNostr.publicKeyHex,
                nickname: "Alice"
            )
            vm.registerNostrKeyMapping(remoteNostr.publicKeyHex, for: accountPeerID)
            vm.registerGeoDMGeohash("9q8yy", for: locationGeoPeerID)
            vm.registerNostrKeyMapping(remoteNostr.publicKeyHex, for: locationGeoPeerID)
            vm.unifiedPeerService.refreshPeers()

            let now = Date()
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "ble-dm-unread",
                    sender: "Alice",
                    content: "nearby BLE DM",
                    timestamp: now.addingTimeInterval(-20),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: shortPeerID
                ),
                to: .directPeer(shortPeerID)
            )
            vm.markPrivateChatUnread(shortPeerID)
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "account-nip17-unread",
                    sender: "Alice",
                    content: "account NIP-17 DM",
                    timestamp: now.addingTimeInterval(-10),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: accountPeerID
                ),
                to: .directPeer(accountPeerID)
            )
            vm.markPrivateChatUnread(accountPeerID)
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "geo-dm-isolated",
                    sender: "Alice",
                    content: "location GeoDM",
                    timestamp: now.addingTimeInterval(-5),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: locationGeoPeerID
                ),
                to: .directPeer(locationGeoPeerID)
            )
            vm.markPrivateChatUnread(locationGeoPeerID)

            #expect(await TestHelpers.waitUntil({
                vm.flushPersistedPrivateHistorySynchronously()
                return FileManager.default.fileExists(atPath: url.path)
            }, timeout: TestConstants.settleTimeout))

            let model = PeerListModel(chatViewModel: vm, conversations: vm.conversations, favoritesProvider: { [:] })
            let row = try #require(model.inboxRows.first(where: { $0.pinKey == fingerprint }))
            #expect(row.peerID == stablePeerID)
            #expect(row.hasUnread)

            model.toggleUnread(for: row)

            let updatedRow = try #require(model.inboxRows.first(where: { $0.pinKey == fingerprint }))
            #expect(!updatedRow.hasUnread)
            #expect(!vm.conversations.unreadConversations.contains(.directPeer(stablePeerID)))
            #expect(!vm.conversations.unreadConversations.contains(.directPeer(shortPeerID)))
            #expect(!vm.conversations.unreadConversations.contains(.directPeer(accountPeerID)))
            #expect(vm.conversations.unreadConversations.contains(.directPeer(locationGeoPeerID)))

            // Reverse direction from accountPeerID clears both Noise aliases while leaving locationGeoPeerID untouched.
            vm.markPrivateChatUnread(shortPeerID)
            vm.markPrivateChatUnread(stablePeerID)
            vm.markPrivateChatUnread(accountPeerID)
            vm.setInboxConversationUnread(false, for: accountPeerID, pinKey: accountPeerID.id)
            #expect(!vm.conversations.unreadConversations.contains(.directPeer(shortPeerID)))
            #expect(!vm.conversations.unreadConversations.contains(.directPeer(stablePeerID)))
            #expect(!vm.conversations.unreadConversations.contains(.directPeer(accountPeerID)))
            #expect(vm.conversations.unreadConversations.contains(.directPeer(locationGeoPeerID)))

            let (reloaded, _, _, d2, s2) = makeViewModel(keychain: keychain, historyURL: url)
            defer { d2.removePersistentDomain(forName: s2) }
            #expect(await TestHelpers.waitUntil(
                { reloaded.conversations.conversationsByID[.directPeer(shortPeerID)]?.messages.map(\.id) == ["ble-dm-unread"] },
                timeout: TestConstants.settleTimeout
            ))
            #expect(!reloaded.conversations.unreadConversations.contains(.directPeer(shortPeerID)))
            #expect(!reloaded.conversations.unreadConversations.contains(.directPeer(stablePeerID)))
            #expect(!reloaded.conversations.unreadConversations.contains(.directPeer(accountPeerID)))
            #expect(reloaded.conversations.unreadConversations.contains(.directPeer(locationGeoPeerID)))

            // Deleting a location GeoDM sharing the same mapped pubkey leaves the account NIP-17 DM intact.
            vm.deleteInboxConversation(peerID: locationGeoPeerID, pinKey: locationGeoPeerID.id, isGroup: false)
            #expect(vm.conversations.conversationsByID[.directPeer(locationGeoPeerID)] == nil)
            #expect(vm.conversations.conversationsByID[.directPeer(accountPeerID)] != nil)

            // Deleting with mixed-case shortPeerID pinKey and uppercase transport fingerprint still removes the route.
            if let mockTransport = vm.meshService as? MockTransport {
                mockTransport.peerFingerprints[shortPeerID] = fingerprint.uppercased()
            }
            vm.deleteInboxConversation(peerID: shortPeerID, pinKey: shortPeerID.id.uppercased(), isGroup: false)
            #expect(vm.nostrPeerRouteStore.route(forFingerprint: fingerprint) == nil)
            #expect(vm.conversations.conversationsByID[.directPeer(accountPeerID)] == nil)
        }
    }

    @Test("PeerListModel toggleUnread followed by startPrivateChat clears unread badge when linked account or offline aliases exist")
    func peerListModelToggleUnreadThenStartPrivateChatClearsRowUnread() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let keychain = MockKeychain()
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("cvm-paired-unread-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent("private-chats.sealed")
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

            let (vm, _, _, defaults, suiteName) = makeViewModel(keychain: keychain, historyURL: url)
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let noiseKey = Data((0..<32).map { UInt8($0 &+ 0x44) })
            let fingerprint = noiseKey.sha256Fingerprint()
            let stablePeerID = PeerID(hexData: noiseKey)
            let shortPeerID = PeerID(publicKey: noiseKey)
            let remoteNostr = try NostrIdentity.generate()
            let accountPeerID = PeerID(nostr_: remoteNostr.publicKeyHex)

            vm.nostrPeerRouteStore.upsert(
                noisePublicKey: noiseKey,
                nostrPubkey: remoteNostr.publicKeyHex,
                nickname: "Alice"
            )
            vm.registerNostrKeyMapping(remoteNostr.publicKeyHex, for: accountPeerID)
            vm.unifiedPeerService.refreshPeers()

            let now = Date()
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "pair-short-1",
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
                    id: "pair-stable-1",
                    sender: "Alice",
                    content: "noise message",
                    timestamp: now.addingTimeInterval(-20),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: stablePeerID
                ),
                to: .directPeer(stablePeerID)
            )
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "pair-account-1",
                    sender: "Alice",
                    content: "account NIP-17 message",
                    timestamp: now.addingTimeInterval(-10),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: accountPeerID
                ),
                to: .directPeer(accountPeerID)
            )
            let nonFavNoise = Data((0..<32).map { UInt8($0 &+ 0x66) })
            let nonFavStable = PeerID(hexData: nonFavNoise)
            let nonFavShort = PeerID(publicKey: nonFavNoise)
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "nonfav-short-1",
                    sender: "Bob",
                    content: "short message",
                    timestamp: now.addingTimeInterval(-5),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: nonFavShort
                ),
                to: .directPeer(nonFavShort)
            )
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "nonfav-stable-1",
                    sender: "Bob",
                    content: "stable message",
                    timestamp: now.addingTimeInterval(-3),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: nonFavStable
                ),
                to: .directPeer(nonFavStable)
            )

            let model = PeerListModel(chatViewModel: vm, conversations: vm.conversations, favoritesProvider: { [:] })
            let initialRow = try #require(model.inboxRows.first(where: { $0.pinKey == fingerprint }))
            #expect(initialRow.peerID == stablePeerID)
            #expect(!initialRow.hasUnread)

            // 1. Noise -> accountPeerID: marking unread on the Noise row marks existing direct aliases
            //    while leaving accountPeerID read so opening the Noise row clears row.hasUnread cleanly.
            model.toggleUnread(for: initialRow)
            let markedRow = try #require(model.inboxRows.first(where: { $0.pinKey == fingerprint }))
            #expect(markedRow.hasUnread)
            #expect(vm.conversations.unreadConversations.contains(.directPeer(stablePeerID)))
            #expect(vm.conversations.unreadConversations.contains(.directPeer(shortPeerID)))
            #expect(!vm.conversations.unreadConversations.contains(.directPeer(accountPeerID)))

            vm.startPrivateChat(with: markedRow.peerID)
            vm.endPrivateChat()
            #expect(await TestHelpers.waitUntil(
                { model.inboxRows.first(where: { $0.pinKey == fingerprint })?.hasUnread == false },
                timeout: TestConstants.settleTimeout
            ))
            #expect(!vm.conversations.unreadConversations.contains(.directPeer(stablePeerID)))
            #expect(!vm.conversations.unreadConversations.contains(.directPeer(shortPeerID)))
            #expect(!vm.conversations.unreadConversations.contains(.directPeer(accountPeerID)))

            // 2. accountPeerID -> Noise: marking the account row unread leaves stablePeerID read.
            let accountRow = try #require(model.inboxRows.first(where: { $0.peerID == accountPeerID }))
            #expect(!accountRow.hasUnread)
            model.toggleUnread(for: accountRow)
            let markedAccountRow = try #require(model.inboxRows.first(where: { $0.peerID == accountPeerID }))
            #expect(markedAccountRow.hasUnread)
            #expect(vm.conversations.unreadConversations.contains(.directPeer(accountPeerID)))
            #expect(!vm.conversations.unreadConversations.contains(.directPeer(stablePeerID)))
            vm.startPrivateChat(with: markedAccountRow.peerID)
            vm.endPrivateChat()
            #expect(await TestHelpers.waitUntil({
                let clearedAccount = model.inboxRows.first(where: { $0.peerID == accountPeerID })?.hasUnread == false
                let contactClear = model.inboxRows.first(where: { $0.pinKey == fingerprint })?.hasUnread == false
                return clearedAccount && contactClear
            }, timeout: TestConstants.settleTimeout))
            #expect(!vm.conversations.unreadConversations.contains(.directPeer(accountPeerID)))
            #expect(!vm.conversations.unreadConversations.contains(.directPeer(stablePeerID)))

            // 3. Offline non-favorite 16-hex -> 64-hex: marking the 16-hex row unread leaves stablePeerID read.
            let nonFavShortRow = try #require(model.inboxRows.first(where: { $0.pinKey == nonFavShort.id }))
            model.toggleUnread(for: nonFavShortRow)
            let markedNonFavShortRow = try #require(model.inboxRows.first(where: { $0.pinKey == nonFavShort.id }))
            #expect(markedNonFavShortRow.hasUnread)
            #expect(vm.conversations.unreadConversations.contains(.directPeer(nonFavShort)))
            #expect(!vm.conversations.unreadConversations.contains(.directPeer(nonFavStable)))
            vm.startPrivateChat(with: markedNonFavShortRow.peerID)
            vm.endPrivateChat()
            #expect(await TestHelpers.waitUntil(
                { model.inboxRows.first(where: { $0.pinKey == nonFavShort.id })?.hasUnread == false },
                timeout: TestConstants.settleTimeout
            ))
            #expect(!vm.conversations.unreadConversations.contains(.directPeer(nonFavShort)))
            #expect(!vm.conversations.unreadConversations.contains(.directPeer(nonFavStable)))

            // 4. Reconnected non-favorite mesh peer whose history is stored under stablePeerID:
            //    row.peerID is bobShort while row.pinKey is bobFP and row.hasUnread queries bobStable.
            let mockTransport = try #require(vm.meshService as? MockTransport)
            let bobNoise = Data((0..<32).map { UInt8($0 &+ 0x77) })
            let bobFP = bobNoise.sha256Fingerprint()
            let bobStable = PeerID(hexData: bobNoise)
            let bobShort = PeerID(publicKey: bobNoise)
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "reconnected-bob-1",
                    sender: "ReconnectedBob",
                    content: "prior stable DM",
                    timestamp: now.addingTimeInterval(-2),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: bobStable
                ),
                to: .directPeer(bobStable)
            )
            mockTransport.peerFingerprints[bobShort] = bobFP
            mockTransport.peerFingerprints[bobStable] = bobFP
            let bobSnapshots = [
                TransportPeerSnapshot(
                    peerID: bobShort,
                    nickname: "ReconnectedBob",
                    isConnected: true,
                    noisePublicKey: bobNoise,
                    lastSeen: now
                )
            ]
            mockTransport.updatePeerSnapshots(bobSnapshots)
            vm.unifiedPeerService.didUpdatePeerSnapshots(bobSnapshots)
            #expect(await TestHelpers.waitUntil(
                { model.inboxRows.first(where: { $0.pinKey == bobFP })?.peerID == bobShort },
                timeout: TestConstants.settleTimeout
            ))
            let bobRow = try #require(model.inboxRows.first(where: { $0.pinKey == bobFP }))
            #expect(!bobRow.hasUnread)

            model.toggleUnread(for: bobRow)
            let markedBobInbox = try #require(model.inboxRows.first(where: { $0.pinKey == bobFP }))
            let markedBobMesh = try #require(model.meshRows.first(where: { $0.peerID == bobShort }))
            #expect(markedBobInbox.hasUnread)
            #expect(markedBobMesh.hasUnread)
            #expect(vm.conversations.conversationsByID[.directPeer(bobShort)] == nil)
            #expect(vm.conversations.unreadConversations == [.directPeer(bobStable)])

            vm.startPrivateChat(with: markedBobInbox.peerID)
            vm.endPrivateChat()
            #expect(await TestHelpers.waitUntil({
                let inboxClear = model.inboxRows.first(where: { $0.pinKey == bobFP })?.hasUnread == false
                let meshClear = model.meshRows.first(where: { $0.peerID == bobShort })?.hasUnread == false
                return inboxClear && meshClear
            }, timeout: TestConstants.settleTimeout))
            #expect(vm.conversations.unreadConversations.isEmpty)

            // 5. Connected Nostr-route contact with existing stablePeerID + shortPeerID + accountPeerID:
            //    toggling unread online flags both Noise aliases without touching accountPeerID, so
            //    disconnecting before opening keeps row.hasUnread true and opening clears it cleanly.
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "pair-short-2",
                    sender: "Alice",
                    content: "connected ble message",
                    timestamp: now.addingTimeInterval(-1),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: shortPeerID
                ),
                to: .directPeer(shortPeerID)
            )
            mockTransport.peerFingerprints[shortPeerID] = fingerprint
            mockTransport.peerFingerprints[stablePeerID] = fingerprint
            let aliceSnapshots = [
                TransportPeerSnapshot(
                    peerID: shortPeerID,
                    nickname: "Alice",
                    isConnected: true,
                    noisePublicKey: noiseKey,
                    lastSeen: now
                )
            ]
            mockTransport.updatePeerSnapshots(aliceSnapshots)
            vm.unifiedPeerService.didUpdatePeerSnapshots(aliceSnapshots)
            #expect(await TestHelpers.waitUntil(
                { model.inboxRows.first(where: { $0.pinKey == fingerprint })?.peerID == shortPeerID },
                timeout: TestConstants.settleTimeout
            ))
            let aliceOnlineRow = try #require(model.inboxRows.first(where: { $0.pinKey == fingerprint }))
            model.toggleUnread(for: aliceOnlineRow)
            #expect(vm.conversations.unreadConversations.contains(.directPeer(shortPeerID)))
            #expect(vm.conversations.unreadConversations.contains(.directPeer(stablePeerID)))
            #expect(!vm.conversations.unreadConversations.contains(.directPeer(accountPeerID)))

            mockTransport.peerFingerprints.removeValue(forKey: shortPeerID)
            mockTransport.peerFingerprints.removeValue(forKey: stablePeerID)
            mockTransport.updatePeerSnapshots([])
            vm.unifiedPeerService.didUpdatePeerSnapshots([])
            #expect(await TestHelpers.waitUntil(
                { model.inboxRows.first(where: { $0.pinKey == fingerprint })?.peerID == stablePeerID },
                timeout: TestConstants.settleTimeout
            ))
            let aliceDisconnectedRow = try #require(model.inboxRows.first(where: { $0.pinKey == fingerprint }))
            #expect(aliceDisconnectedRow.hasUnread)

            vm.startPrivateChat(with: aliceDisconnectedRow.peerID)
            vm.endPrivateChat()
            #expect(await TestHelpers.waitUntil(
                { model.inboxRows.first(where: { $0.pinKey == fingerprint })?.hasUnread == false },
                timeout: TestConstants.settleTimeout
            ))
            #expect(vm.conversations.unreadConversations.isEmpty)
        }
    }

    @Test("Marking unread while connected preserves inbox badge across disconnect onto empty 64-hex stable alias and clears on open")
    func connectedToggleUnreadPreservesBadgeAcrossDisconnectOntoEmptyStableAlias() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let (vm, _, url, defaults, suiteName) = makeViewModel()
            defer {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                defaults.removePersistentDomain(forName: suiteName)
            }

            let noiseKey = Data((0..<32).map { UInt8($0 &+ 0x88) })
            let fingerprint = noiseKey.sha256Fingerprint()
            let stablePeerID = PeerID(hexData: noiseKey)
            let shortPeerID = PeerID(publicKey: noiseKey)
            let remoteNostr = try NostrIdentity.generate()
            let accountPeerID = PeerID(nostr_: remoteNostr.publicKeyHex)
            defer { FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: noiseKey) }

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
            vm.registerNostrKeyMapping(remoteNostr.publicKeyHex, for: accountPeerID)
            vm.unifiedPeerService.refreshPeers()

            let mockTransport = try #require(vm.meshService as? MockTransport)
            let now = Date()
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "ble-history-1",
                    sender: "Alice",
                    content: "connected chat history",
                    timestamp: now.addingTimeInterval(-10),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: shortPeerID
                ),
                to: .directPeer(shortPeerID)
            )
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "account-history-1",
                    sender: "Alice",
                    content: "account nip17 history",
                    timestamp: now.addingTimeInterval(-5),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: accountPeerID
                ),
                to: .directPeer(accountPeerID)
            )

            // Prior offline unread/read toggle materializes an empty 64-hex stable conversation.
            let model = PeerListModel(chatViewModel: vm, conversations: vm.conversations)
            let initialOfflineRow = try #require(model.inboxRows.first(where: { $0.pinKey == fingerprint }))
            #expect(initialOfflineRow.peerID == stablePeerID)
            model.toggleUnread(for: initialOfflineRow)
            let unreadOfflineRow = try #require(model.inboxRows.first(where: { $0.pinKey == fingerprint }))
            #expect(unreadOfflineRow.hasUnread)
            model.toggleUnread(for: unreadOfflineRow)
            #expect(vm.conversations.conversationsByID[.directPeer(stablePeerID)]?.messages.isEmpty == true)
            #expect(vm.conversations.unreadConversations.isEmpty)

            @MainActor func deliverPeerListUpdate(_ peers: [PeerID]) async {
                vm.didReceiveTransportEvent(.peerListUpdated(peers))
                for _ in 0..<5 { await Task.yield() }
            }

            @MainActor func connectContact(
                key: Data,
                shortID: PeerID,
                stableID: PeerID,
                fp: String,
                nickname: String
            ) async throws {
                mockTransport.peerFingerprints[shortID] = fp
                mockTransport.peerFingerprints[stableID] = fp
                let snapshots = [
                    TransportPeerSnapshot(
                        peerID: shortID,
                        nickname: nickname,
                        isConnected: true,
                        noisePublicKey: key,
                        lastSeen: Date()
                    )
                ]
                mockTransport.updatePeerSnapshots(snapshots)
                vm.unifiedPeerService.didUpdatePeerSnapshots(snapshots)
                await deliverPeerListUpdate([shortID])
                #expect(await TestHelpers.waitUntil(
                    { model.inboxRows.first(where: { $0.pinKey == fp })?.peerID == shortID },
                    timeout: TestConstants.settleTimeout
                ))
            }

            @MainActor func disconnectContact(
                shortID: PeerID,
                stableID: PeerID,
                fp: String
            ) async throws {
                mockTransport.peerFingerprints.removeValue(forKey: shortID)
                mockTransport.peerFingerprints.removeValue(forKey: stableID)
                mockTransport.updatePeerSnapshots([])
                vm.unifiedPeerService.didUpdatePeerSnapshots([])
                await deliverPeerListUpdate([])
                #expect(await TestHelpers.waitUntil(
                    { model.inboxRows.first(where: { $0.pinKey == fp })?.peerID == stableID },
                    timeout: TestConstants.settleTimeout
                ))
            }

            // 1. Mark unread while connected, disconnect onto the empty 64-hex alias, verify badge
            //    stays preserved (while linked account thread stays untouched), then open disconnected row.
            try await connectContact(
                key: noiseKey,
                shortID: shortPeerID,
                stableID: stablePeerID,
                fp: fingerprint,
                nickname: "Alice"
            )
            let connectedRow = try #require(model.inboxRows.first(where: { $0.pinKey == fingerprint }))
            #expect(!connectedRow.hasUnread)
            model.toggleUnread(for: connectedRow)
            #expect(model.inboxRows.first(where: { $0.pinKey == fingerprint })?.hasUnread == true)
            #expect(vm.conversations.unreadConversations.contains(.directPeer(shortPeerID)))
            #expect(vm.conversations.unreadConversations.contains(.directPeer(stablePeerID)))
            #expect(!vm.conversations.unreadConversations.contains(.directPeer(accountPeerID)))

            // Subsequent peerListUpdated events while connected must preserve empty 64-hex stablePeerID.
            await deliverPeerListUpdate([shortPeerID])
            #expect(model.inboxRows.first(where: { $0.pinKey == fingerprint })?.hasUnread == true)
            #expect(vm.conversations.unreadConversations.contains(.directPeer(shortPeerID)))
            #expect(vm.conversations.unreadConversations.contains(.directPeer(stablePeerID)))

            try await disconnectContact(shortID: shortPeerID, stableID: stablePeerID, fp: fingerprint)
            await deliverPeerListUpdate([])
            let disconnectedRow = try #require(model.inboxRows.first(where: { $0.pinKey == fingerprint }))
            let disconnectedMeshRow = try #require(model.meshRows.first(where: { $0.peerID == stablePeerID }))
            #expect(disconnectedRow.hasUnread)
            #expect(disconnectedMeshRow.hasUnread)
            #expect(vm.hasUnreadMessages(for: stablePeerID))

            // Opening the disconnected row consolidates history and clears every flagged alias.
            vm.startPrivateChat(with: disconnectedRow.peerID)
            vm.endPrivateChat()
            #expect(await TestHelpers.waitUntil({
                let inboxClear = model.inboxRows.first(where: { $0.pinKey == fingerprint })?.hasUnread == false
                let meshClear = model.meshRows.first(where: { $0.peerID == stablePeerID })?.hasUnread == false
                return inboxClear && meshClear
            }, timeout: TestConstants.settleTimeout))
            #expect(vm.conversations.unreadConversations.isEmpty)

            // 2. Fresh contact with 16-hex history + empty 64-hex alias, mark unread while connected,
            //    and open while still connected to confirm connected opening also clears every flagged alias.
            let bobKey = Data((0..<32).map { UInt8($0 &+ 0x91) })
            let bobFP = bobKey.sha256Fingerprint()
            let bobStable = PeerID(hexData: bobKey)
            let bobShort = PeerID(publicKey: bobKey)
            let bobNostr = try NostrIdentity.generate()
            defer { FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: bobKey) }

            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: bobKey,
                peerNostrPublicKey: bobNostr.npub,
                peerNickname: "Bob"
            )
            vm.nostrPeerRouteStore.upsert(
                noisePublicKey: bobKey,
                nostrPubkey: bobNostr.publicKeyHex,
                nickname: "Bob"
            )
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "ble-history-2",
                    sender: "Bob",
                    content: "connected chat history 2",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: bobShort
                ),
                to: .directPeer(bobShort)
            )
            vm.setInboxConversationUnread(true, for: bobStable, pinKey: bobFP)
            vm.setInboxConversationUnread(false, for: bobStable, pinKey: bobFP)
            #expect(vm.conversations.conversationsByID[.directPeer(bobStable)]?.messages.isEmpty == true)

            try await connectContact(
                key: bobKey,
                shortID: bobShort,
                stableID: bobStable,
                fp: bobFP,
                nickname: "Bob"
            )
            let connectedRow2 = try #require(model.inboxRows.first(where: { $0.pinKey == bobFP }))
            model.toggleUnread(for: connectedRow2)
            #expect(model.inboxRows.first(where: { $0.pinKey == bobFP })?.hasUnread == true)
            #expect(vm.conversations.unreadConversations.contains(.directPeer(bobShort)))
            #expect(vm.conversations.unreadConversations.contains(.directPeer(bobStable)))

            vm.startPrivateChat(with: connectedRow2.peerID)
            vm.endPrivateChat()
            #expect(await TestHelpers.waitUntil({
                let inboxClear = model.inboxRows.first(where: { $0.pinKey == bobFP })?.hasUnread == false
                let meshClear = model.meshRows.first(where: { $0.peerID == bobShort })?.hasUnread == false
                return inboxClear && meshClear
            }, timeout: TestConstants.settleTimeout))
            #expect(vm.conversations.unreadConversations.isEmpty)

            // 3. Empty stale 16-hex alias stays unflagged when marking offline 64-hex chat unread,
            //    while zero-message contact with existing empty 64-hex alias keeps badge across disconnect.
            let carolKey = Data((0..<32).map { UInt8($0 &+ 0x99) })
            let carolFP = carolKey.sha256Fingerprint()
            let carolStable = PeerID(hexData: carolKey)
            let carolShort = PeerID(publicKey: carolKey)
            let carolNostr = try NostrIdentity.generate()
            defer { FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: carolKey) }

            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: carolKey,
                peerNostrPublicKey: carolNostr.npub,
                peerNickname: "Carol"
            )
            vm.nostrPeerRouteStore.upsert(
                noisePublicKey: carolKey,
                nostrPubkey: carolNostr.publicKeyHex,
                nickname: "Carol"
            )
            // Materialize an empty stale 16-hex conversation and an empty 64-hex conversation.
            vm.markPrivateChatUnread(carolShort)
            vm.markPrivateChatRead(carolShort)
            vm.markPrivateChatUnread(carolStable)
            vm.markPrivateChatRead(carolStable)
            #expect(vm.conversations.conversationsByID[.directPeer(carolShort)]?.messages.isEmpty == true)
            #expect(vm.conversations.conversationsByID[.directPeer(carolStable)]?.messages.isEmpty == true)

            try await connectContact(
                key: carolKey,
                shortID: carolShort,
                stableID: carolStable,
                fp: carolFP,
                nickname: "Carol"
            )
            let carolOnlineRow = try #require(model.inboxRows.first(where: { $0.pinKey == carolFP }))
            model.toggleUnread(for: carolOnlineRow)
            #expect(model.inboxRows.first(where: { $0.pinKey == carolFP })?.hasUnread == true)
            #expect(vm.conversations.unreadConversations.contains(.directPeer(carolStable)))

            try await disconnectContact(shortID: carolShort, stableID: carolStable, fp: carolFP)
            let carolOfflineRow = try #require(model.inboxRows.first(where: { $0.pinKey == carolFP }))
            #expect(carolOfflineRow.hasUnread)

            vm.startPrivateChat(with: carolOfflineRow.peerID)
            vm.endPrivateChat()
            #expect(await TestHelpers.waitUntil(
                { model.inboxRows.first(where: { $0.pinKey == carolFP })?.hasUnread == false },
                timeout: TestConstants.settleTimeout
            ))
            #expect(vm.conversations.unreadConversations.isEmpty)

            // Offline toggle on non-empty 64-hex chat still skips existing empty stale 16-hex alias.
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "carol-stable-1",
                    sender: "Carol",
                    content: "stable message",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: carolStable
                ),
                to: .directPeer(carolStable)
            )
            vm.markPrivateChatUnread(carolShort)
            vm.markPrivateChatRead(carolShort)
            let carolOfflineWithHistory = try #require(model.inboxRows.first(where: { $0.pinKey == carolFP }))
            model.toggleUnread(for: carolOfflineWithHistory)
            #expect(vm.conversations.unreadConversations == [.directPeer(carolStable)])
            vm.startPrivateChat(with: carolOfflineWithHistory.peerID)
            vm.endPrivateChat()
            #expect(vm.conversations.unreadConversations.isEmpty)

            // 4. Connected favorite/routed contact whose 64-hex conversation has NEVER been
            //    materialized still preserves unread badge across disconnect onto 64-hex ID
            //    (both with 16-hex BLE history and with zero messages), then clears on open.
            let daveKey = Data((0..<32).map { UInt8($0 &+ 0xA1) })
            let daveFP = daveKey.sha256Fingerprint()
            let daveStable = PeerID(hexData: daveKey)
            let daveShort = PeerID(publicKey: daveKey)
            let daveNostr = try NostrIdentity.generate()
            defer { FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: daveKey) }

            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: daveKey,
                peerNostrPublicKey: daveNostr.npub,
                peerNickname: "Dave"
            )
            vm.nostrPeerRouteStore.upsert(
                noisePublicKey: daveKey,
                nostrPubkey: daveNostr.publicKeyHex,
                nickname: "Dave"
            )
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "dave-ble-1",
                    sender: "Dave",
                    content: "ble only without prior stable chat",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: daveShort
                ),
                to: .directPeer(daveShort)
            )
            #expect(vm.conversations.conversationsByID[.directPeer(daveStable)] == nil)

            try await connectContact(
                key: daveKey,
                shortID: daveShort,
                stableID: daveStable,
                fp: daveFP,
                nickname: "Dave"
            )
            let daveOnlineRow = try #require(model.inboxRows.first(where: { $0.pinKey == daveFP }))
            model.toggleUnread(for: daveOnlineRow)
            #expect(vm.conversations.unreadConversations.contains(.directPeer(daveShort)))
            #expect(vm.conversations.unreadConversations.contains(.directPeer(daveStable)))

            try await disconnectContact(shortID: daveShort, stableID: daveStable, fp: daveFP)
            #expect(model.inboxRows.first(where: { $0.pinKey == daveFP })?.hasUnread == true)
            vm.startPrivateChat(with: daveStable)
            vm.endPrivateChat()
            #expect(vm.conversations.unreadConversations.isEmpty)

            // Zero-message new Nostr-routed contact with neither conversation materialized yet.
            let eveKey = Data((0..<32).map { UInt8($0 &+ 0xB2) })
            let eveFP = eveKey.sha256Fingerprint()
            let eveStable = PeerID(hexData: eveKey)
            let eveShort = PeerID(publicKey: eveKey)
            let eveNostr = try NostrIdentity.generate()
            vm.nostrPeerRouteStore.upsert(
                noisePublicKey: eveKey,
                nostrPubkey: eveNostr.publicKeyHex,
                nickname: "Eve"
            )
            try await connectContact(
                key: eveKey,
                shortID: eveShort,
                stableID: eveStable,
                fp: eveFP,
                nickname: "Eve"
            )
            let eveOnlineRow = try #require(model.inboxRows.first(where: { $0.pinKey == eveFP }))
            model.toggleUnread(for: eveOnlineRow)
            #expect(vm.conversations.conversationsByID[.directPeer(eveShort)] == nil)
            #expect(vm.conversations.unreadConversations == [.directPeer(eveStable)])

            // Opening and closing a 0-message chat materializes an empty 16-hex entry;
            // marking unread afterwards must still avoid flagging the empty 16-hex alias.
            vm.startPrivateChat(with: eveShort)
            vm.endPrivateChat()
            #expect(vm.conversations.conversationsByID[.directPeer(eveShort)]?.messages.isEmpty == true)
            #expect(vm.conversations.unreadConversations.isEmpty)
            #expect(await TestHelpers.waitUntil(
                { model.inboxRows.first(where: { $0.pinKey == eveFP })?.hasUnread == false },
                timeout: TestConstants.settleTimeout
            ))
            let eveReopenedRow = try #require(model.inboxRows.first(where: { $0.pinKey == eveFP }))
            #expect(!eveReopenedRow.hasUnread)
            model.toggleUnread(for: eveReopenedRow)
            #expect(vm.conversations.unreadConversations == [.directPeer(eveStable)])

            await deliverPeerListUpdate([eveShort])
            #expect(model.inboxRows.first(where: { $0.pinKey == eveFP })?.hasUnread == true)
            #expect(vm.conversations.unreadConversations == [.directPeer(eveStable)])

            try await disconnectContact(shortID: eveShort, stableID: eveStable, fp: eveFP)
            await deliverPeerListUpdate([])
            #expect(model.inboxRows.first(where: { $0.pinKey == eveFP })?.hasUnread == true)
            #expect(vm.conversations.unreadConversations == [.directPeer(eveStable)])
            vm.startPrivateChat(with: eveStable)
            vm.endPrivateChat()
            #expect(vm.conversations.unreadConversations.isEmpty)

            // Offline one-sided favorite (not in unifiedPeers when offline) also preserves empty 64-hex unread across peerListUpdated and disconnect.
            let frankKey = Data((0..<32).map { UInt8($0 &+ 0xC3) })
            let frankFP = frankKey.sha256Fingerprint()
            let frankStable = PeerID(hexData: frankKey)
            let frankShort = PeerID(publicKey: frankKey)
            defer { FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: frankKey) }
            #expect(FavoritesPersistenceService.shared.addFavorite(
                peerNoisePublicKey: frankKey,
                peerNickname: "Frank"
            ))
            vm.unifiedPeerService.refreshPeers()
            #expect(await TestHelpers.waitUntil(
                { model.inboxRows.contains(where: { $0.pinKey == frankFP }) },
                timeout: TestConstants.settleTimeout
            ))

            let frankOfflineRow = try #require(model.inboxRows.first(where: { $0.pinKey == frankFP }))
            model.toggleUnread(for: frankOfflineRow)
            await deliverPeerListUpdate([])
            #expect(model.inboxRows.first(where: { $0.pinKey == frankFP })?.hasUnread == true)
            #expect(vm.conversations.unreadConversations == [.directPeer(frankStable)])

            try await connectContact(
                key: frankKey,
                shortID: frankShort,
                stableID: frankStable,
                fp: frankFP,
                nickname: "Frank"
            )
            await deliverPeerListUpdate([frankShort])
            #expect(model.inboxRows.first(where: { $0.pinKey == frankFP })?.hasUnread == true)

            try await disconnectContact(shortID: frankShort, stableID: frankStable, fp: frankFP)
            await deliverPeerListUpdate([])
            #expect(model.inboxRows.first(where: { $0.pinKey == frankFP })?.hasUnread == true)
            vm.startPrivateChat(with: frankStable)
            vm.endPrivateChat()
            #expect(vm.conversations.unreadConversations.isEmpty)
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
            BitchatMessage(id: "persist-1", sender: "Alice", content: "remember me", timestamp: Date(), isRelay: false, isPrivate: true, senderPeerID: peer),
            to: convID
        )
        vm1.conversations.markUnread(convID)
        // Cold-launch `loadAsync` defers saves until it settles, so flush until sealed on disk.
        #expect(await TestHelpers.waitUntil({
            vm1.flushPersistedPrivateHistorySynchronously()
            return FileManager.default.fileExists(atPath: url.path)
        }, timeout: TestConstants.settleTimeout))

        let (vm2, _, _, d2, s2) = makeViewModel(keychain: keychain, historyURL: url)
        defer { d2.removePersistentDomain(forName: s2) }
        #expect(await TestHelpers.waitUntil(
            { vm2.conversations.conversationsByID[convID]?.messages.map(\.id) == ["persist-1"] },
            timeout: TestConstants.settleTimeout
        ))
        #expect(vm2.conversations.unreadConversations.contains(convID))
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
