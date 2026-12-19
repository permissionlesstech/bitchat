//
// AccountThreadIdentityTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

/// An account DM and a location-channel DM from the same Nostr key reach two
/// different local identities. They live in different threads, and a reply is
/// signed only by the identity of its own thread.
@Suite("Account and location DM thread identity")
@MainActor
struct AccountThreadIdentityTests {

    private func makeViewModel() -> (ChatViewModel, cleanup: () -> Void) {
        let suiteName = "account-thread-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("account-thread-\(UUID().uuidString)", isDirectory: true)
        let keychain = MockKeychain()
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            readReceiptsDefaults: defaults,
            encryptedHistoryStore: EncryptedHistoryStore(
                keychain: keychain,
                fileURL: folder.appendingPathComponent("history.enc"),
                persistenceEnabledProvider: { true }
            )
        )
        return (vm, {
            try? FileManager.default.removeItem(at: folder)
            defaults.removePersistentDomain(forName: suiteName)
        })
    }

    private func pmWrap(
        _ messageID: String,
        from sender: NostrIdentity,
        to recipient: NostrIdentity
    ) throws -> NostrEvent {
        let encoded = try #require(
            NostrEmbeddedBitChat.encodePMForNostrNoRecipient(content: "text of \(messageID)", messageID: messageID)
        )
        return try NostrProtocol.createPrivateMessage(
            content: encoded, recipientPubkey: recipient.publicKeyHex, senderIdentity: sender
        )
    }

    // MARK: - Conversation key

    @Test
    func locationKeyDiffersFromTheAccountKeyAndPerGeohash() {
        let pubkey = String(repeating: "ab", count: 32)
        let location = PeerID(nostr_: pubkey, geohash: "u4pruy")

        #expect(location.isGeoDM)
        #expect(location.bare.count == 16)
        let isHex = location.bare.allSatisfy { $0.isHexDigit }
        #expect(isHex)
        #expect(location != PeerID(nostr_: pubkey))
        #expect(location != PeerID(nostr_: pubkey, geohash: "u4pruz"))
        #expect(location != PeerID(nostr_: String(repeating: "cd", count: 32), geohash: "u4pruy"))
        #expect(location == PeerID(nostr_: pubkey.uppercased(), geohash: "U4PRUY"))
    }

    // MARK: - Geohash binding

    @Test
    func aThreadKeepsItsFirstGeohash() {
        let (vm, cleanup) = makeViewModel()
        defer { cleanup() }
        let thread = PeerID(nostr_: String(repeating: "ab", count: 32), geohash: "u4pruy")

        vm.registerGeoDMGeohash("", for: thread)
        #expect(vm.geohashForGeoDM(thread) == nil)
        vm.registerGeoDMGeohash("u4pruy", for: thread)
        vm.registerGeoDMGeohash("9q8yy", for: thread)
        #expect(vm.geohashForGeoDM(thread) == "u4pruy")

        // Only GeoDM keys take a geohash.
        let meshPeer = PeerID(str: "0011223344556677")
        vm.registerGeoDMGeohash("u4pruy", for: meshPeer)
        #expect(vm.geohashForGeoDM(meshPeer) == nil)

        // A removed binding can be set again.
        vm.removeGeoDMGeohash(for: thread)
        vm.registerGeoDMGeohash("9q8yy", for: thread)
        #expect(vm.geohashForGeoDM(thread) == "9q8yy")
    }

    @Test
    func msgLookupInALocationChannelOpensTheBoundLocationThread() {
        let (vm, cleanup) = makeViewModel()
        defer { cleanup() }
        let pubkey = String(repeating: "ab", count: 32)
        let locationThread = PeerID(nostr_: pubkey, geohash: "u4pruy")
        vm.switchLocationChannel(to: .location(GeohashChannel(level: .city, geohash: "u4pruy")))
        vm.geoNicknames = [pubkey: "alice"]

        #expect(vm.getPeerIDForNickname("alice") == locationThread)
        #expect(vm.nostrKeyMapping[locationThread] == pubkey)
        #expect(vm.geohashForGeoDM(locationThread) == "u4pruy")
        #expect(vm.nostrKeyMapping[PeerID(nostr_: pubkey)] == nil)
    }

    // MARK: - End to end

    @Test
    func accountThreadReplyUsesTheAccountRoute() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (vm, cleanup) = makeViewModel()
            defer { cleanup() }
            let account = try #require(vm.currentNostrIdentity())
            let contact = try NostrIdentity.generate()
            let thread = PeerID(nostr_: contact.publicKeyHex)

            await vm.nostrCoordinator.inbound.processNostrMessage(try pmWrap("account-1", from: contact, to: account))

            vm.sendPrivateMessage("reply", to: thread)
            let reply = try #require(
                vm.privateChats[thread]?.first { $0.content == "reply" && $0.senderPeerID == vm.myPeerID }
            )
            #expect(vm.messageRouter.markDelivered(reply.id, for: [thread]))
        }
    }

    @Test
    func accountThreadReplyUsesTheAccountAfterALocationPacketFromTheSameKey() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (vm, cleanup) = makeViewModel()
            defer { cleanup() }
            let account = try #require(vm.currentNostrIdentity())
            let geohash = "u4pruydq"
            let locationIdentity = try vm.deriveNostrIdentity(forGeohash: geohash)
            let contact = try NostrIdentity.generate()
            let thread = PeerID(nostr_: contact.publicKeyHex)
            let locationThread = PeerID(nostr_: contact.publicKeyHex, geohash: geohash)

            // 1. The contact writes to the account.
            await vm.nostrCoordinator.inbound.processNostrMessage(try pmWrap("account-1", from: contact, to: account))
            #expect(vm.privateChats[thread]?.map(\.id) == ["account-1"])

            // 2. The same key writes to the location identity. It gets its own thread.
            let locationWrap = try pmWrap("location-1", from: contact, to: locationIdentity)
            vm.nostrCoordinator.inbound.handleGiftWrap(locationWrap, id: locationIdentity, geohash: geohash)
            #expect(await TestHelpers.waitUntil(
                { vm.privateChats[locationThread]?.map(\.id) == ["location-1"] },
                timeout: TestConstants.longTimeout
            ))
            #expect(vm.privateChats[thread]?.map(\.id) == ["account-1"])
            #expect(vm.geohashForGeoDM(thread) == nil)
            #expect(vm.geohashForGeoDM(locationThread) == geohash)

            // 3. The reply in the account thread goes out on the account route.
            vm.sendPrivateMessage("reply", to: thread)
            let reply = try #require(
                vm.privateChats[thread]?.first { $0.content == "reply" && $0.senderPeerID == vm.myPeerID }
            )
            #expect(vm.messageRouter.markDelivered(reply.id, for: [thread]))

            // 4. The reply in the location thread stays off the account route.
            vm.sendPrivateMessage("geo reply", to: locationThread)
            let geoReply = try #require(
                vm.privateChats[locationThread]?.first { $0.content == "geo reply" && $0.senderPeerID == vm.myPeerID }
            )
            #expect(geoReply.deliveryStatus == .sending)
            #expect(!vm.messageRouter.markDelivered(geoReply.id, for: [locationThread]))
        }
    }

    @Test
    func blockingALocationUserRemovesEachOfTheirThreads() async {
        await SharedStateTestGate.shared.withSharedAccess {
            let (vm, cleanup) = makeViewModel()
            defer { cleanup() }
            let blocked = String(repeating: "ab", count: 32)
            let other = String(repeating: "cd", count: 32)
            let threads = [
                PeerID(nostr_: blocked),
                PeerID(nostr_: blocked, geohash: "u4pruy"),
                PeerID(nostr_: blocked, geohash: "9q8yy")
            ]
            let otherThread = PeerID(nostr_: other, geohash: "u4pruy")
            for (index, thread) in (threads + [otherThread]).enumerated() {
                vm.registerNostrKeyMapping(thread == otherThread ? other : blocked, for: thread)
                _ = vm.conversations.append(
                    BitchatMessage(
                        id: "m\(index)", sender: "x", content: "hi", timestamp: Date(),
                        isRelay: false, isPrivate: true, senderPeerID: thread
                    ),
                    to: .directPeer(thread)
                )
            }

            vm.blockGeohashUser(pubkeyHexLowercased: blocked, displayName: "x")

            for thread in threads {
                #expect(vm.privateChats[thread]?.isEmpty ?? true)
            }
            #expect(vm.privateChats[otherThread]?.map(\.id) == ["m3"])
        }
    }

    // MARK: - Stored history

    private func row(_ id: String, _ sender: PeerID, at seconds: TimeInterval) -> BitchatMessage {
        BitchatMessage(
            id: id, sender: "x", content: id, timestamp: Date(timeIntervalSince1970: seconds),
            isRelay: false, isPrivate: true, senderPeerID: sender
        )
    }

    @Test
    func storedLegacyLocationThreadMovesToItsGeohashKey() {
        let locationPubkey = String(repeating: "a1", count: 32)
        let accountPubkey = String(repeating: "b2", count: 32)
        let currentPubkey = String(repeating: "c3", count: 32)
        let unmappedPubkey = String(repeating: "d4", count: 32)
        let legacy = PeerID(nostr_: locationPubkey)
        let moved = PeerID(nostr_: locationPubkey, geohash: "u4pru")
        let account = PeerID(nostr_: accountPubkey)
        let current = PeerID(nostr_: currentPubkey, geohash: "9q8yy")
        let unmapped = PeerID(nostr_: unmappedPubkey)
        let me = PeerID(str: "0011223344556677")
        let cutoff = Date(timeIntervalSince1970: 1_005)
        let snapshot = EncryptedHistoryStore.Snapshot(
            messagesByPeerID: [
                legacy.id: [row("l-in", legacy, at: 1_001), row("l-out", me, at: 1_002)],
                account.id: [row("a-in", account, at: 1_003)],
                current.id: [row("c-in", current, at: 1_004)],
                unmapped.id: [row("u-in", unmapped, at: 1_005)]
            ],
            timersByPeerID: [legacy.id: .hours24, account.id: .days7],
            unreadPeerIDs: [legacy.id, account.id],
            nostrKeyMapping: [legacy.id: locationPubkey, account.id: accountPubkey, current.id: currentPubkey],
            geoDMGeohashByPeerID: [legacy.id: "u4pru", current.id: "9q8yy", unmapped.id: "u4pru"],
            deletedBeforeByKey: [legacy.id: cutoff, locationPubkey: cutoff]
        )

        let result = snapshot.movingLocationThreadsToGeohashKeys()

        #expect(result.messagesByPeerID[legacy.id] == nil)
        #expect(result.messagesByPeerID[moved.id]?.map(\.id) == ["l-in", "l-out"])
        #expect(result.messagesByPeerID[moved.id]?.map(\.senderPeerID) == [moved, me])
        #expect(result.timersByPeerID == [moved.id: .hours24, account.id: .days7])
        #expect(Set(result.unreadPeerIDs) == [moved.id, account.id])
        #expect(result.nostrKeyMapping == [moved.id: locationPubkey, account.id: accountPubkey, current.id: currentPubkey])
        #expect(result.geoDMGeohashByPeerID == [moved.id: "u4pru", current.id: "9q8yy", unmapped.id: "u4pru"])
        #expect(result.deletedBeforeByKey == [moved.id: cutoff, locationPubkey: cutoff])
        // An account thread, a thread already on its geohash key, and a
        // binding without a pubkey stay where they are.
        #expect(result.messagesByPeerID[account.id]?.map(\.id) == ["a-in"])
        #expect(result.messagesByPeerID[current.id]?.map(\.id) == ["c-in"])
        #expect(result.messagesByPeerID[unmapped.id]?.map(\.id) == ["u-in"])
        #expect(snapshot.movingLocationThreadsToGeohashKeys() == result)
        #expect(result.movingLocationThreadsToGeohashKeys() == result)
    }

    @Test
    func storedLegacyLocationThreadMergesIntoAnExistingGeohashThread() {
        let pubkey = String(repeating: "e5", count: 32)
        let legacy = PeerID(nostr_: pubkey)
        let moved = PeerID(nostr_: pubkey, geohash: "u4pru")
        let snapshot = EncryptedHistoryStore.Snapshot(
            messagesByPeerID: [
                legacy.id: [row("old", legacy, at: 1_001), row("dup", legacy, at: 1_003)],
                moved.id: [row("dup", moved, at: 1_003), row("new", moved, at: 1_002)]
            ],
            timersByPeerID: [legacy.id: .days7, moved.id: .hours24],
            unreadPeerIDs: [legacy.id, moved.id],
            nostrKeyMapping: [legacy.id: pubkey, moved.id: pubkey],
            geoDMGeohashByPeerID: [legacy.id: "u4pru", moved.id: "u4pru"],
            deletedBeforeByKey: [
                legacy.id: Date(timeIntervalSince1970: 1_010),
                moved.id: Date(timeIntervalSince1970: 1_005)
            ]
        )

        let result = snapshot.movingLocationThreadsToGeohashKeys()

        #expect(result.messagesByPeerID.keys.sorted() == [moved.id])
        #expect(result.messagesByPeerID[moved.id]?.map(\.id) == ["old", "new", "dup"])
        #expect(result.messagesByPeerID[moved.id]?.allSatisfy { $0.senderPeerID == moved } == true)
        #expect(result.timersByPeerID == [moved.id: .hours24])
        #expect(result.unreadPeerIDs == [moved.id])
        #expect(result.nostrKeyMapping == [moved.id: pubkey])
        #expect(result.geoDMGeohashByPeerID == [moved.id: "u4pru"])
        #expect(result.deletedBeforeByKey == [moved.id: Date(timeIntervalSince1970: 1_010)])
    }

    /// Left on the old key, these records would be dropped: READ would go out
    /// again, or for a read that was withheld, and a deleted message could
    /// come back.
    @Test
    func storedLegacyLocationThreadKeepsItsReadAndDeleteRecords() {
        let locationPubkey = String(repeating: "f6", count: 32)
        let accountPubkey = String(repeating: "07", count: 32)
        let legacy = PeerID(nostr_: locationPubkey)
        let moved = PeerID(nostr_: locationPubkey, geohash: "u4pru")
        let account = PeerID(nostr_: accountPubkey)
        let snapshot = EncryptedHistoryStore.Snapshot(
            messagesByPeerID: [
                legacy.id: [row("sent", legacy, at: 1_001), row("held", legacy, at: 1_002)],
                account.id: [row("sent", account, at: 1_003)]
            ],
            unreadPeerIDs: [legacy.id],
            firstUnreadMessageIDByPeerID: [legacy.id: "held"],
            nostrKeyMapping: [legacy.id: locationPubkey, account.id: accountPubkey],
            geoDMGeohashByPeerID: [legacy.id: "u4pru"],
            scopedReadReceipts: [
                ScopedReadReceipt(threadID: legacy.id, messageID: "sent"),
                ScopedReadReceipt(threadID: legacy.id, messageID: "held"),
                ScopedReadReceipt(threadID: account.id, messageID: "sent")
            ],
            scopedWithheldReadReceipts: [ScopedReadReceipt(threadID: legacy.id, messageID: "held")],
            deletedThreadMessages: [
                .init(threadID: legacy.id, messageID: "gone"),
                .init(threadID: account.id, messageID: "gone")
            ]
        )

        let result = snapshot.movingLocationThreadsToGeohashKeys()

        #expect(Set(result.scopedReadReceipts) == [
            ScopedReadReceipt(threadID: moved.id, messageID: "sent"),
            ScopedReadReceipt(threadID: moved.id, messageID: "held"),
            ScopedReadReceipt(threadID: account.id, messageID: "sent")
        ])
        #expect(result.scopedWithheldReadReceipts == [ScopedReadReceipt(threadID: moved.id, messageID: "held")])
        #expect(result.deletedThreadMessages == [
            .init(threadID: moved.id, messageID: "gone"),
            .init(threadID: account.id, messageID: "gone")
        ])
        #expect(result.firstUnreadMessageIDByPeerID == [moved.id: "held"])
    }
}
