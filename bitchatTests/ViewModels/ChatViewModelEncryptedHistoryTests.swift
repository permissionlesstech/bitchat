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

            // 2. accountPeerID -> Noise: opening the Noise row above consolidated `pair-account-1`
            //    into `stablePeerID`, so seed a fresh account-DM message before testing the reverse flow.
            _ = vm.conversations.append(
                BitchatMessage(
                    id: "pair-account-2",
                    sender: "Alice",
                    content: "account NIP-17 follow-up",
                    timestamp: now.addingTimeInterval(-1),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: accountPeerID
                ),
                to: .directPeer(accountPeerID)
            )
            model.refreshNow()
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
