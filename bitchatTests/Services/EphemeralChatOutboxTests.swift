//
// EphemeralChatOutboxTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

@Suite("A chat set to Ephemeral keeps its queued messages off disk")
@MainActor
struct EphemeralChatOutboxTests {
    /// One installation: a keychain, preferences in Everyday Mode with local
    /// history on, and the files of the stores under test.
    @MainActor
    private final class Installation {
        let keychain = MockKeychain()
        let suiteName = "ephemeral-outbox-\(UUID().uuidString)"
        let defaults: UserDefaults
        let notificationCenter = NotificationCenter()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ephemeral-outbox-\(UUID().uuidString)", isDirectory: true)

        var outboxURL: URL { directory.appendingPathComponent("outbox.sealed") }
        var historyURL: URL { directory.appendingPathComponent("history.enc") }
        var groupOutboxURL: URL { directory.appendingPathComponent("group_outbox.sealed") }

        init() {
            defaults = UserDefaults(suiteName: suiteName)!
            defaults.removePersistentDomain(forName: suiteName)
        }

        func makeOutboxStore() -> MessageOutboxStore {
            MessageOutboxStore(
                keychain: keychain,
                fileURL: outboxURL,
                defaults: defaults,
                notificationCenter: notificationCenter
            )
        }

        func makeHistoryStore() -> EncryptedHistoryStore {
            EncryptedHistoryStore(keychain: keychain, fileURL: historyURL, persistenceEnabledProvider: { true })
        }

        func makeGroupOutboxStore() -> GroupOutboxStore {
            GroupOutboxStore(
                keychain: keychain,
                fileURL: groupOutboxURL,
                defaults: defaults,
                notificationCenter: notificationCenter,
                loadSynchronously: true
            )
        }

        /// A launch of the app over this installation's files.
        func launch(transport: MockTransport = MockTransport(), historyOnDisk: Bool = false) -> ChatViewModel {
            ChatViewModel(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: keychain),
                identityManager: MockIdentityManager(keychain),
                transport: transport,
                locationManager: LocationChannelManager(storage: defaults),
                userDefaults: defaults,
                readReceiptsDefaults: defaults,
                outboxStore: makeOutboxStore(),
                encryptedHistoryStore: historyOnDisk
                    ? makeHistoryStore()
                    : EncryptedHistoryStore(keychain: keychain, persistsToDisk: false, persistenceEnabledProvider: { true })
            )
        }

        /// The text of every direct message the outbox file holds.
        func directMessagesOnDisk() -> [String] {
            makeOutboxStore().load().values.flatMap { $0 }.map(\.content).sorted()
        }

        /// The IDs of every group message the group outbox file holds.
        func groupMessagesOnDisk() -> [String] {
            AppSupportFileStore.drainPendingWrites()
            return makeGroupOutboxStore().entries.map(\.messageID).sorted()
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        }
    }

    private let stablePeer = PeerID(hexData: Data(repeating: 0xAB, count: 32))
    private var shortPeer: PeerID { stablePeer.toShort() }
    private let otherPeer = PeerID(str: "0102030405060708")

    private func groupEntry(_ messageID: String, groupID: Data) -> GroupOutboxStore.Entry {
        GroupOutboxStore.Entry(
            groupID: groupID,
            messageID: messageID,
            payload: Data("sealed-\(messageID)".utf8),
            pendingMemberFingerprints: ["fp-alice"],
            hadMeshDeliveryAtSend: false,
            createdAt: Date()
        )
    }

    // MARK: - Direct messages

    @Test("A direct message queued in an Ephemeral chat is held in memory only")
    func directMessageInEphemeralChatIsHeldInMemoryOnly() {
        let installation = Installation()
        defer { installation.cleanUp() }
        let transport = MockTransport()
        let viewModel = installation.launch(transport: transport)

        viewModel.setDisappearingTimer(.ephemeral, for: shortPeer)
        viewModel.sendPrivateMessage("secret", to: shortPeer)
        viewModel.sendPrivateMessage("kept", to: otherPeer)

        #expect(installation.directMessagesOnDisk() == ["kept"])
        // Still queued: it goes out when the peer comes back.
        transport.connectedPeers.insert(shortPeer)
        transport.securePeers = [shortPeer]
        viewModel.messageRouter.flushOutbox(for: shortPeer)
        #expect(transport.sentPrivateMessages.map(\.content) == ["secret"])
    }

    @Test(
        "A direct message queued under the other routing ID of an Ephemeral chat stays off disk",
        arguments: [true, false]
    )
    func directMessageUnderOtherRoutingIDStaysOffDisk(timerOnNoiseKeyID: Bool) {
        let installation = Installation()
        defer { installation.cleanUp() }
        let viewModel = installation.launch()
        let timerPeer = timerOnNoiseKeyID ? stablePeer : shortPeer
        let sendPeer = timerOnNoiseKeyID ? shortPeer : stablePeer

        viewModel.setDisappearingTimer(.ephemeral, for: timerPeer)
        viewModel.sendPrivateMessage("secret", to: sendPeer)
        viewModel.sendPrivateMessage("kept", to: otherPeer)

        #expect(installation.directMessagesOnDisk() == ["kept"])
    }

    @Test("A queued direct message stays off disk after its Ephemeral chat moves to another peer ID")
    func queuedDirectMessageStaysOffDiskAfterChatMigration() {
        let installation = Installation()
        defer { installation.cleanUp() }
        let viewModel = installation.launch()
        let oldPeer = PeerID(str: "1111111111111111")
        let newPeer = PeerID(str: "2222222222222222")

        viewModel.setDisappearingTimer(.ephemeral, for: oldPeer)
        viewModel.sendPrivateMessage("secret", to: oldPeer)
        #expect(installation.directMessagesOnDisk().isEmpty)

        viewModel.migratePrivateChat(from: oldPeer, to: newPeer)
        #expect(viewModel.disappearingTimer(for: newPeer) == .ephemeral)
        // Any later save of the outbox, here caused by an unrelated chat.
        viewModel.sendPrivateMessage("kept", to: otherPeer)

        #expect(installation.directMessagesOnDisk() == ["kept"])
    }

    @Test("A direct message that an older build saved for an Ephemeral chat leaves the file once the timers load")
    func savedDirectMessageOfEphemeralChatLeavesFileAfterTimersLoad() async {
        let installation = Installation()
        defer { installation.cleanUp() }
        installation.makeOutboxStore().save([
            shortPeer: [MessageOutboxStore.QueuedMessage(
                content: "secret", nickname: "Peer", messageID: "saved-1", timestamp: Date()
            )],
            otherPeer: [MessageOutboxStore.QueuedMessage(
                content: "kept", nickname: "Other", messageID: "saved-2", timestamp: Date()
            )]
        ])
        let writer = installation.makeHistoryStore()
        writer.setTimer(.ephemeral, for: shortPeer)
        writer.save(from: ConversationStore(), nostrKeyMapping: [:], synchronous: true)
        #expect(installation.directMessagesOnDisk() == ["kept", "secret"])

        let viewModel = installation.launch(historyOnDisk: true)
        let timersLoaded = await TestHelpers.waitUntil(
            { !viewModel.encryptedHistoryStore.hasPendingTimerLoad },
            timeout: TestConstants.settleTimeout
        )

        #expect(timersLoaded)
        #expect(viewModel.disappearingTimer(for: shortPeer) == .ephemeral)
        #expect(installation.directMessagesOnDisk() == ["kept"])
    }

    // MARK: - Group messages

    @Test("A group message queued for an Ephemeral group is held in memory only")
    func groupMessageForEphemeralGroupIsHeldInMemoryOnly() {
        let installation = Installation()
        defer { installation.cleanUp() }
        let ephemeralGroup = Data(repeating: 0x11, count: 16)
        let savedGroup = Data(repeating: 0x22, count: 16)
        let store = installation.makeGroupOutboxStore()
        store.isRAMOnlyGroup = { $0 == ephemeralGroup }

        _ = store.enqueue(groupEntry("secret", groupID: ephemeralGroup))
        _ = store.enqueue(groupEntry("kept", groupID: savedGroup))

        #expect(installation.groupMessagesOnDisk() == ["kept"])
        #expect(store.entries.map(\.messageID) == ["secret", "kept"])
    }

    @Test("A group outbox that holds only Ephemeral groups leaves no file")
    func groupOutboxWithOnlyEphemeralGroupsLeavesNoFile() {
        let installation = Installation()
        defer { installation.cleanUp() }
        let ephemeralGroup = Data(repeating: 0x11, count: 16)
        let store = installation.makeGroupOutboxStore()
        store.isRAMOnlyGroup = { $0 == ephemeralGroup }

        _ = store.enqueue(groupEntry("secret", groupID: ephemeralGroup))
        AppSupportFileStore.drainPendingWrites()

        #expect(!FileManager.default.fileExists(atPath: installation.groupOutboxURL.path))
        #expect(store.entries.map(\.messageID) == ["secret"])
    }

    @Test("Switching a group to Ephemeral removes its queued messages from the file")
    func switchingGroupToEphemeralRemovesItsQueuedMessagesFromFile() {
        let installation = Installation()
        defer { installation.cleanUp() }
        let group = Data(repeating: 0x11, count: 16)
        let savedGroup = Data(repeating: 0x22, count: 16)
        var ephemeralGroups: Set<Data> = []
        let store = installation.makeGroupOutboxStore()
        store.isRAMOnlyGroup = { ephemeralGroups.contains($0) }
        _ = store.enqueue(groupEntry("secret", groupID: group))
        _ = store.enqueue(groupEntry("kept", groupID: savedGroup))
        #expect(installation.groupMessagesOnDisk() == ["kept", "secret"])

        ephemeralGroups.insert(group)
        store.refreshPersistence()

        #expect(installation.groupMessagesOnDisk() == ["kept"])
        #expect(store.entries.map(\.messageID) == ["secret", "kept"])
    }

    @Test("The app tells the group outbox which groups are Ephemeral")
    func appTellsGroupOutboxWhichGroupsAreEphemeral() throws {
        let installation = Installation()
        defer { installation.cleanUp() }
        let viewModel = installation.launch()
        let groupID = Data(repeating: 0x11, count: 16)
        let otherGroupID = Data(repeating: 0x22, count: 16)
        let isRAMOnlyGroup = try #require(viewModel.groupOutboxStore?.isRAMOnlyGroup)
        #expect(!isRAMOnlyGroup(groupID))

        viewModel.setDisappearingTimer(.ephemeral, for: PeerID(groupID: groupID))

        #expect(isRAMOnlyGroup(groupID))
        #expect(!isRAMOnlyGroup(otherGroupID))
    }
}
