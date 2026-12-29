//
// ChatGroupCoordinatorContextTests.swift
// bitchatTests
//
// Exercises `ChatGroupCoordinator`'s group-state authorization against a
// mock `ChatGroupContext` and a real in-memory `GroupStore`, with real
// Ed25519 creator signatures. The Noise session binding is modelled by
// `MockChatGroupContext.fingerprintsByPeerID` (what `meshFingerprint(for:)`
// reports for the authenticated session peer). Store-level pinning is
// covered by `GroupStoreTests`; wire/crypto by `GroupProtocolTests`.
//

import CryptoKit
import Foundation
import Testing
import BitFoundation
@testable import bitchat

// MARK: - Mock Context

@MainActor
private final class MockChatGroupContext: ChatGroupContext {
    // Identity & state
    let nickname = "me"
    let myPeerID: PeerID
    var selectedPrivateChatPeer: PeerID?
    var isAppActive = true
    var isPrivateHistoryReadyForGroupPruning = true
    let groupStore: GroupStore
    var groupOutboxStore: GroupOutboxStore?

    private let identity: TestIdentity

    init(identity: TestIdentity, groupStore: GroupStore? = nil) {
        self.identity = identity
        self.myPeerID = identity.peerID
        self.groupStore = groupStore ?? GroupStore(keychain: MockKeychain(), persistsToDisk: false)
    }

    func myNoiseFingerprint() -> String { identity.fingerprint }
    func mySigningPublicKey() -> Data { identity.member.signingKey }
    func signWithNoiseKey(_ data: Data) -> Data? { identity.sign(data) }

    // Peers: the fingerprint each Noise session authenticated.
    var fingerprintsByPeerID: [PeerID: String] = [:]
    var senderNostrPubkeysByPeerID: [PeerID: String] = [:]
    var nostrPubkeyHexByFingerprint: [String: String] = [:]
    var cryptoIdentitiesByPeerID: [PeerID: (fingerprint: String, signingKey: Data)] = [:]
    var peerNicknamesByPeerID: [PeerID: String] = [:]
    var peerIDsByNickname: [String: PeerID] = [:]
    var connectedPeers: Set<PeerID> = []
    var ownNostrIdentity: NostrIdentity?
    var blockedFingerprints: Set<String> = []
    var blockedNostrPubkeys: Set<String> = []
    var dmRelayConnected = true
    /// Members with a direct mesh link (what `connectedPeerID(forFingerprint:)` reports).
    var connectedFingerprints: Set<String> = []

    func getPeerIDForNickname(_ nickname: String) -> PeerID? { peerIDsByNickname[nickname] }
    func isPeerConnected(_ peerID: PeerID) -> Bool { connectedPeers.contains(peerID) }
    func peerNickname(for peerID: PeerID) -> String? { peerNicknamesByPeerID[peerID] }
    func meshFingerprint(for peerID: PeerID) -> String? { fingerprintsByPeerID[peerID] }
    func senderNostrPubkeyHex(for peerID: PeerID) -> String? { senderNostrPubkeysByPeerID[peerID] }
    func cryptoIdentity(for peerID: PeerID) -> (fingerprint: String, signingKey: Data)? { cryptoIdentitiesByPeerID[peerID] }
    func connectedPeerID(forFingerprint fingerprint: String) -> PeerID? {
        connectedFingerprints.contains(fingerprint) ? PeerID(str: String(fingerprint.prefix(16))) : nil
    }
    func myNostrPubkeyHex() -> String? { ownNostrIdentity?.publicKeyHex }
    func currentNostrIdentity() -> NostrIdentity? { ownNostrIdentity }
    func nostrPubkeyHex(forFingerprint fingerprint: String) -> String? { nostrPubkeyHexByFingerprint[fingerprint] }
    func isFingerprintBlocked(_ fingerprint: String) -> Bool { blockedFingerprints.contains(fingerprint) }
    func isNostrPubkeyBlocked(_ pubkeyHexLowercased: String) -> Bool {
        blockedNostrPubkeys.contains(pubkeyHexLowercased.lowercased())
    }
    func isNostrDMRelayConnected() -> Bool { dmRelayConnected }

    // Transport
    private(set) var sentNostrInvitesByPubkey: [(payload: Data, pubkeyHex: String)] = []
    private(set) var confirmedNostrSends: [(payload: Data, pubkeyHex: String)] = []
    var confirmedNostrHandler: ((Data, String, @escaping @MainActor (Bool) -> Void) -> Void)?

    var meshInvites: [(Data, PeerID)] = []
    var meshKeyUpdates: [(Data, PeerID)] = []
    var confirmedStateHandler: ((Data, GroupStore.PendingKeyDelivery.Kind, GroupMember, @escaping @MainActor (Bool) -> Void) -> Void)?
    func sendGroupInvitePayload(_ payload: Data, to peerID: PeerID) { meshInvites.append((payload, peerID)) }
    func sendGroupKeyUpdatePayload(_ payload: Data, to peerID: PeerID) { meshKeyUpdates.append((payload, peerID)) }
    var isStealthMode: Bool = false
    var broadcastedGroupPayloads: [Data] = []

    func broadcastGroupMessagePayload(_ payload: Data) {
        broadcastedGroupPayloads.append(payload)
    }
    func sendGroupStateViaNostrConfirmed(
        _ payload: Data,
        kind: GroupStore.PendingKeyDelivery.Kind,
        to member: GroupMember,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        if kind == .invite, let hex = nostrPubkeyHex(forFingerprint: member.fingerprint) ?? member.nostrPubkeyHex {
            sentNostrInvitesByPubkey.append((payload, hex))
        }
        if let confirmedStateHandler {
            confirmedStateHandler(payload, kind, member, completion)
        } else {
            completion(true)
        }
    }
    func sendGroupMessageViaNostrConfirmed(
        _ payload: Data,
        toPubkeyHex pubkeyHex: String,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        confirmedNostrSends.append((payload, pubkeyHex))
        if let handler = confirmedNostrHandler {
            handler(payload, pubkeyHex, completion)
        } else {
            completion(true)
        }
    }

    // Conversation intents
    private let conversations = ConversationStore()
    private(set) var appendedMessages: [(message: BitchatMessage, peerID: PeerID)] = []
    private(set) var deliveryStatusUpdates: [(messageID: String, status: DeliveryStatus)] = []
    private(set) var unreadMarkedPeers: [PeerID] = []
    private(set) var notifiedMessages: [(from: String, message: String, peerID: PeerID)] = []
    private(set) var removedPrivateChats: [PeerID] = []
    private(set) var cancelledOutgoingMediaPeers: [PeerID] = []
    private(set) var endPrivateChatCount = 0
    private(set) var systemMessages: [String] = []

    func privateMessages(for peerID: PeerID) -> [BitchatMessage] {
        appendedMessages.filter { $0.peerID == peerID }.map(\.message)
    }

    @discardableResult
    func appendPrivateMessage(_ message: BitchatMessage, to peerID: PeerID) -> Bool {
        guard conversations.append(message, to: .directPeer(peerID)) else { return false }
        appendedMessages.append((message, peerID))
        return true
    }
    func setPrivateMessageDeliveryStatus(_ status: DeliveryStatus, forMessageID messageID: String) {
        deliveryStatusUpdates.append((messageID, status))
    }
    func markPrivateChatUnread(_ peerID: PeerID) { unreadMarkedPeers.append(peerID) }
    func cancelOutgoingMediaSends(forPeerID peerID: PeerID) { cancelledOutgoingMediaPeers.append(peerID) }
    func removePrivateChat(_ peerID: PeerID) { removedPrivateChats.append(peerID) }
    func startPrivateChat(with peerID: PeerID) { selectedPrivateChatPeer = peerID }
    func endPrivateChat() { endPrivateChatCount += 1 }
    func addSystemMessage(_ content: String) { systemMessages.append(content) }
    private(set) var localPrivateSystemMessages: [(content: String, peerID: PeerID)] = []
    func addLocalPrivateSystemMessage(_ content: String, to peerID: PeerID) {
        localPrivateSystemMessages.append((content, peerID))
    }
    func notifyPrivateMessage(from senderName: String, message: String, peerID: PeerID) {
        notifiedMessages.append((senderName, message, peerID))
    }

    func clearRecordedEffects() {
        unreadMarkedPeers.removeAll()
        notifiedMessages.removeAll()
        removedPrivateChats.removeAll()
        cancelledOutgoingMediaPeers.removeAll()
        endPrivateChatCount = 0
        systemMessages.removeAll()
    }
}

/// Runs scheduled callbacks on the test's main actor as its clock advances.
@MainActor
private final class GroupRetryClock {
    private(set) var date = Date()
    private struct Wakeup {
        let date: Date
        let task: Task<Void, Never>
        let action: @MainActor @Sendable () -> Void
    }
    private var wakeups: [Wakeup] = []

    func schedule(_ delay: TimeInterval, _ action: @escaping @MainActor @Sendable () -> Void) -> Task<Void, Never> {
        let task = Task<Void, Never> {}
        wakeups.append(Wakeup(date: date.addingTimeInterval(delay), task: task, action: action))
        return task
    }

    func advance(by interval: TimeInterval) {
        let end = date.addingTimeInterval(interval)
        while let index = wakeups.indices.min(by: { wakeups[$0].date < wakeups[$1].date }),
              wakeups[index].date <= end {
            let wakeup = wakeups.remove(at: index)
            date = wakeup.date
            if !wakeup.task.isCancelled { wakeup.action() }
        }
        date = end
    }
}

// MARK: - Fixtures

/// A Noise identity (fingerprint → short peer ID) plus a real Ed25519
/// signing key, so creator signatures verify for real.
private struct TestIdentity {
    let fingerprint: String
    let nickname: String
    private let signingKey = Curve25519.Signing.PrivateKey()

    init(seed: UInt8, nickname: String) {
        fingerprint = Data(repeating: seed, count: 32).hexEncodedString()
        self.nickname = nickname
    }

    var peerID: PeerID { PeerID(str: String(fingerprint.prefix(16))) }

    var member: GroupMember {
        GroupMember(fingerprint: fingerprint, signingKey: signingKey.publicKey.rawRepresentation, nickname: nickname)
    }

    /// A roster entry claiming this identity's fingerprint and nickname but
    /// pinning `forger`'s signing key — how a forged roster impersonates
    /// real members.
    func impersonated(by forger: TestIdentity) -> GroupMember {
        GroupMember(fingerprint: fingerprint, signingKey: forger.member.signingKey, nickname: nickname)
    }

    func sign(_ data: Data) -> Data? { try? signingKey.signature(for: data) }
}

// MARK: - Tests

@MainActor
struct ChatGroupCoordinatorContextTests {
    private let me = TestIdentity(seed: 0x0E, nickname: "me")
    private let creator = TestIdentity(seed: 0xC1, nickname: "creator")
    private let member = TestIdentity(seed: 0xA2, nickname: "member")
    private let attacker = TestIdentity(seed: 0xEE, nickname: "creator")

    private let groupID = Data((0..<16).map { UInt8($0) })
    private let groupKey = Data(repeating: 0x42, count: 32)
    private let joinedEpoch: UInt32 = 3

    /// A creator-signed state payload, encoded for the wire.
    private func statePayload(
        epoch: UInt32,
        members: [GroupMember],
        creatorFingerprint: String,
        key: Data,
        signedBy signer: TestIdentity
    ) throws -> Data {
        let group = BitchatGroup(
            groupID: groupID,
            name: "trail crew",
            epoch: epoch,
            members: members,
            creatorFingerprint: creatorFingerprint
        )
        let payload = try #require(GroupStatePayload.makeSigned(group: group, key: key, sign: signer.sign))
        return try #require(payload.encode())
    }

    /// State from the real creator over their authenticated session.
    private func creatorState(epoch: UInt32, members: [GroupMember], key: Data) throws -> Data {
        try statePayload(epoch: epoch, members: members, creatorFingerprint: creator.fingerprint, key: key, signedBy: creator)
    }

    /// Joins the group through the coordinator (the creator's invite), opens
    /// its chat, and clears the join side effects. Both the creator and the
    /// attacker hold Noise sessions with us.
    private func makeJoinedGroup() throws -> (MockChatGroupContext, ChatGroupCoordinator, BitchatGroup) {
        let context = MockChatGroupContext(identity: me)
        let coordinator = ChatGroupCoordinator(context: context)
        context.fingerprintsByPeerID[creator.peerID] = creator.fingerprint
        context.fingerprintsByPeerID[attacker.peerID] = attacker.fingerprint

        let invite = try creatorState(epoch: joinedEpoch, members: [creator.member, member.member, me.member], key: groupKey)
        coordinator.handleGroupInvitePayload(from: creator.peerID, payload: invite)

        let joined = try #require(context.groupStore.group(withID: groupID))
        #expect(joined.creatorFingerprint == creator.fingerprint)
        #expect(context.systemMessages.count == 1) // the join notice
        context.selectedPrivateChatPeer = joined.peerID
        context.clearRecordedEffects()
        return (context, coordinator, joined)
    }

    private func expectUnchanged(_ context: MockChatGroupContext, joined: BitchatGroup) {
        #expect(context.groupStore.group(withID: groupID) == joined)
        #expect(context.groupStore.key(forGroupID: groupID) == groupKey)
        #expect(context.removedPrivateChats.isEmpty)
        #expect(context.endPrivateChatCount == 0)
        #expect(context.systemMessages.isEmpty)
    }

    // MARK: Takeover

    @Test
    func nonCreatorNamingItselfCreatorAtHigherEpochIsRejected() throws {
        let (context, coordinator, joined) = try makeJoinedGroup()

        // Self-named creator, self-signed, at the highest epoch, with every
        // real member re-pinned to the attacker's key. Passes the sender and
        // signature checks; only the stored-creator pin stops it.
        let hijack = try statePayload(
            epoch: .max,
            members: [attacker.member, me.member, creator.impersonated(by: attacker), member.impersonated(by: attacker)],
            creatorFingerprint: attacker.fingerprint,
            key: Data(repeating: 0xAB, count: 32),
            signedBy: attacker
        )
        coordinator.handleGroupKeyUpdatePayload(from: attacker.peerID, payload: hijack)
        expectUnchanged(context, joined: joined)
        coordinator.handleGroupInvitePayload(from: attacker.peerID, payload: hijack)
        expectUnchanged(context, joined: joined)

        // The attacker's epoch did not lock the real creator out.
        let rotatedKey = Data(repeating: 0x5A, count: 32)
        let rotation = try creatorState(epoch: joinedEpoch + 1, members: [creator.member, member.member, me.member], key: rotatedKey)
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: rotation)
        #expect(context.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 1)
        #expect(context.groupStore.key(forGroupID: groupID) == rotatedKey)
    }

    @Test
    func stateNamingTheStoredCreatorWithAnotherSigningKeyIsRejected() throws {
        let (context, coordinator, joined) = try makeJoinedGroup()
        // Even a session that resolves to the stored creator's fingerprint
        // cannot re-pin the creator's signing key.
        let impostorPeerID = PeerID(str: "00112233aabbccdd")
        context.fingerprintsByPeerID[impostorPeerID] = creator.fingerprint

        let repin = try statePayload(
            epoch: joinedEpoch + 1,
            members: [creator.impersonated(by: attacker), member.member, me.member],
            creatorFingerprint: creator.fingerprint,
            key: Data(repeating: 0xAB, count: 32),
            signedBy: attacker
        )
        coordinator.handleGroupKeyUpdatePayload(from: impostorPeerID, payload: repin)

        expectUnchanged(context, joined: joined)
    }

    // MARK: Deletion

    @Test
    func nonCreatorRosterOmittingUsDoesNotDeleteTheGroup() throws {
        let (context, coordinator, joined) = try makeJoinedGroup()

        let eviction = try statePayload(
            epoch: joinedEpoch + 1,
            members: [attacker.member, creator.impersonated(by: attacker)],
            creatorFingerprint: attacker.fingerprint,
            key: Data(repeating: 0xAB, count: 32),
            signedBy: attacker
        )
        coordinator.handleGroupKeyUpdatePayload(from: attacker.peerID, payload: eviction)

        expectUnchanged(context, joined: joined)
    }

    // MARK: Legitimate creator

    @Test
    func creatorRotationIsAccepted() throws {
        let (context, coordinator, joined) = try makeJoinedGroup()

        let rotatedKey = Data(repeating: 0x5A, count: 32)
        let rotation = try creatorState(epoch: joinedEpoch + 1, members: [creator.member, me.member], key: rotatedKey)
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: rotation)

        let stored = try #require(context.groupStore.group(withID: groupID))
        #expect(stored.epoch == joinedEpoch + 1)
        #expect(stored.members == [creator.member, me.member])
        #expect(stored.creator == joined.creator)
        #expect(context.groupStore.key(forGroupID: groupID) == rotatedKey)
        #expect(context.removedPrivateChats.isEmpty)
        #expect(context.systemMessages.isEmpty) // not a new membership
    }

    @Test
    func creatorRemovalStillRemovesTheGroup() throws {
        let (context, coordinator, joined) = try makeJoinedGroup()

        // What `notifyRemovedMember` sends: the rotated roster without us,
        // under a throwaway all-zero key.
        let removal = try creatorState(
            epoch: joinedEpoch + 1,
            members: [creator.member, member.member],
            key: Data(count: BitchatGroup.keyLength)
        )
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: removal)

        #expect(context.groupStore.group(withID: groupID) == nil)
        #expect(context.groupStore.key(forGroupID: groupID) == nil)
        #expect(context.removedPrivateChats == [joined.peerID])
        #expect(context.cancelledOutgoingMediaPeers == [joined.peerID])
        #expect(context.endPrivateChatCount == 1)
        #expect(context.systemMessages.count == 1) // "removed from group"

        let delayedInvite = try creatorState(epoch: joinedEpoch, members: joined.members, key: groupKey)
        coordinator.handleGroupInvitePayload(from: creator.peerID, payload: delayedInvite)
        #expect(context.groupStore.group(withID: groupID) == nil)

        let staleMessage = try GroupCrypto.sealMessage(
            content: "stale after removal", messageID: "stale-after-removal",
            senderNickname: creator.nickname, senderSigningKey: creator.member.signingKey,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000), groupID: groupID,
            epoch: joinedEpoch, key: groupKey, sign: creator.sign
        )
        #expect(coordinator.handleGroupMessagePayload(staleMessage, timestamp: Date(), viaNostr: true))

        let freshKey = Data(repeating: 0x11, count: BitchatGroup.keyLength)
        let freshMessage = try GroupCrypto.sealMessage(
            content: "after reinvite", messageID: "after-reinvite",
            senderNickname: creator.nickname, senderSigningKey: creator.member.signingKey,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000), groupID: groupID,
            epoch: joinedEpoch + 2, key: freshKey, sign: creator.sign
        )
        #expect(!coordinator.handleGroupMessagePayload(freshMessage, timestamp: Date(), viaNostr: true))

        let freshInvite = try creatorState(epoch: joinedEpoch + 2, members: joined.members, key: freshKey)
        coordinator.handleGroupInvitePayload(from: creator.peerID, payload: freshInvite)
        #expect(context.groupStore.key(forGroupID: groupID) == freshKey)
        #expect(context.privateMessages(for: joined.peerID).map(\.id) == ["after-reinvite"])
    }

    @Test
    func staleCreatorStateIsRejectedIncludingStaleRemoval() throws {
        let (context, coordinator, joined) = try makeJoinedGroup()

        let staleRotation = try creatorState(
            epoch: joinedEpoch - 1,
            members: [creator.member, me.member],
            key: Data(repeating: 0x5A, count: 32)
        )
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: staleRotation)
        expectUnchanged(context, joined: joined)

        // An older removal (e.g. delivered after a re-invite) must not undo
        // the newer membership.
        let staleRemoval = try creatorState(
            epoch: joinedEpoch - 1,
            members: [creator.member, member.member],
            key: Data(count: BitchatGroup.keyLength)
        )
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: staleRemoval)
        expectUnchanged(context, joined: joined)
    }

    @Test
    func blockedCreatorInviteIsDropped() throws {
        let context = MockChatGroupContext(identity: me)
        let coordinator = ChatGroupCoordinator(context: context)
        context.fingerprintsByPeerID[creator.peerID] = creator.fingerprint
        context.blockedFingerprints.insert(creator.fingerprint)

        let invite = try creatorState(epoch: 1, members: [creator.member, me.member], key: groupKey)
        coordinator.handleGroupInvitePayload(from: creator.peerID, payload: invite)

        #expect(context.groupStore.groups.isEmpty)
        #expect(context.systemMessages.isEmpty)
    }

    @Test
    func oversizedOrEmptyGroupNameInviteIsDropped() throws {
        let context = MockChatGroupContext(identity: me)
        let coordinator = ChatGroupCoordinator(context: context)
        context.fingerprintsByPeerID[creator.peerID] = creator.fingerprint

        for badName in ["   ", String(repeating: "x", count: BitchatGroup.maxNameLength + 1)] {
            let group = BitchatGroup(
                groupID: groupID,
                name: badName,
                epoch: 1,
                members: [creator.member, me.member],
                creatorFingerprint: creator.fingerprint
            )
            let payload = try #require(GroupStatePayload.makeSigned(group: group, key: groupKey, sign: creator.sign))
            let encoded = try #require(payload.encode())
            coordinator.handleGroupInvitePayload(from: creator.peerID, payload: encoded)
        }

        #expect(context.groupStore.groups.isEmpty)
        #expect(context.systemMessages.isEmpty)
    }

    @Test
    func backgroundedOpenGroup_marksUnreadAndNotifies() throws {
        let (context, coordinator, joined) = try makeJoinedGroup()
        context.selectedPrivateChatPeer = joined.peerID
        context.isAppActive = false

        let payload = try GroupCrypto.sealMessage(
            content: "ping while locked",
            messageID: "grp-bg-1",
            senderNickname: member.nickname,
            senderSigningKey: member.member.signingKey,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
            groupID: joined.groupID,
            epoch: joined.epoch,
            key: groupKey,
            sign: member.sign
        )
        coordinator.handleGroupMessagePayload(payload, timestamp: Date())

        #expect(context.unreadMarkedPeers == [joined.peerID])
        #expect(context.notifiedMessages.count == 1)
        #expect(context.notifiedMessages.first?.peerID == joined.peerID)

        // When active and viewing the group, no unread badge or notification fires.
        context.clearRecordedEffects()
        context.isAppActive = true
        let foregroundPayload = try GroupCrypto.sealMessage(
            content: "ping while active",
            messageID: "grp-fg-1",
            senderNickname: member.nickname,
            senderSigningKey: member.member.signingKey,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
            groupID: joined.groupID,
            epoch: joined.epoch,
            key: groupKey,
            sign: member.sign
        )
        coordinator.handleGroupMessagePayload(foregroundPayload, timestamp: Date())

        #expect(context.unreadMarkedPeers.isEmpty)
        #expect(context.notifiedMessages.isEmpty)
    }

    @Test
    func delayedGroupMessage_notifiesAsCatchUpAndReactionToggleOffSuppressesNotification() throws {
        let (context, coordinator, joined) = try makeJoinedGroup()
        context.selectedPrivateChatPeer = nil
        context.isAppActive = false

        // Message delayed by 5 minutes (e.g. Tor bootstrap / courier) must still notify.
        let fiveMinutesAgoMs = UInt64((Date().timeIntervalSince1970 - 300) * 1000)
        let delayed = try GroupCrypto.sealMessage(
            content: "delayed ping",
            messageID: "grp-delay-1",
            senderNickname: member.nickname,
            senderSigningKey: member.member.signingKey,
            timestampMs: fiveMinutesAgoMs,
            groupID: joined.groupID,
            epoch: joined.epoch,
            key: groupKey,
            sign: member.sign
        )
        coordinator.handleGroupMessagePayload(delayed, timestamp: Date())
        #expect(context.notifiedMessages.count == 1)

        // First reaction notifies; second reaction (toggle-off) does not notify.
        context.clearRecordedEffects()
        let reactOn = try GroupCrypto.sealMessage(
            content: "[react:grp-dela:❤️]",
            messageID: "grp-react-1",
            senderNickname: member.nickname,
            senderSigningKey: member.member.signingKey,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
            groupID: joined.groupID,
            epoch: joined.epoch,
            key: groupKey,
            sign: member.sign
        )
        coordinator.handleGroupMessagePayload(reactOn, timestamp: Date())
        #expect(context.notifiedMessages.count == 1)

        let reactOff = try GroupCrypto.sealMessage(
            content: "[react:grp-dela:❤️]",
            messageID: "grp-react-2",
            senderNickname: member.nickname,
            senderSigningKey: member.member.signingKey,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
            groupID: joined.groupID,
            epoch: joined.epoch,
            key: groupKey,
            sign: member.sign
        )
        coordinator.handleGroupMessagePayload(reactOff, timestamp: Date())
        #expect(context.notifiedMessages.count == 1)
    }

    // MARK: Hybrid Nostr outbox & routing discovery

    @Test
    func offlineGroupSendQueuesDurablyAndFlushesOnNostrReconnect() throws {
        let outboxKeychain = MockKeychain()
        let outboxURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("group-outbox-\(UUID().uuidString).sealed")
        let suiteName = "group-outbox-coordinator-\(UUID().uuidString)"
        let outboxDefaults = try #require(UserDefaults(suiteName: suiteName))
        outboxDefaults.removePersistentDomain(forName: suiteName)
        let outboxCenter = NotificationCenter()
        defer {
            outboxDefaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: outboxURL)
        }

        let creatorNostrHex = String(repeating: "11", count: 32)
        let memberNostrHex = String(repeating: "22", count: 32)
        let ownNostr = try NostrIdentity.generate()
        let context = MockChatGroupContext(identity: me)
        context.ownNostrIdentity = ownNostr
        context.groupOutboxStore = GroupOutboxStore(
            keychain: outboxKeychain,
            persistsToDisk: true,
            fileURL: outboxURL,
            defaults: outboxDefaults,
            notificationCenter: outboxCenter
        )
        context.dmRelayConnected = false

        var creatorMember = creator.member
        creatorMember.nostrPubkeyHex = creatorNostrHex
        var otherMember = member.member
        otherMember.nostrPubkeyHex = memberNostrHex

        let group = BitchatGroup(
            groupID: groupID,
            name: "kooks",
            epoch: 1,
            members: [creatorMember, otherMember, me.member],
            creatorFingerprint: creator.fingerprint
        )
        #expect(context.groupStore.upsert(group, key: groupKey))

        let coordinator = ChatGroupCoordinator(context: context)
        coordinator.sendGroupMessage("miss you already", to: group.peerID)

        // While offline: local echo starts in `.sending`, nothing sent to relays yet,
        // and the entry is persisted to disk.
        let echoed = try #require(context.appendedMessages.last?.message)
        #expect(echoed.deliveryStatus == .sending)
        #expect(context.confirmedNostrSends.isEmpty)
        #expect(context.groupOutboxStore?.entries.count == 1)

        // Simulate app restart: reload outbox from encrypted disk store.
        let reloadedOutbox = GroupOutboxStore(
            keychain: outboxKeychain,
            persistsToDisk: true,
            fileURL: outboxURL,
            defaults: outboxDefaults,
            notificationCenter: outboxCenter
        )
        #expect(reloadedOutbox.entries.count == 1)
        context.groupOutboxStore = reloadedOutbox

        // Relays come online -> flush confirms delivery to both members and advances `.sending` -> `.sent`.
        context.dmRelayConnected = true
        coordinator.flushPendingNostrDeliveries()

        #expect(Set(context.confirmedNostrSends.map(\.pubkeyHex)) == [creatorNostrHex, memberNostrHex])
        #expect(reloadedOutbox.entries.isEmpty)
        #expect(context.deliveryStatusUpdates.contains { $0.messageID == echoed.id && $0.status == .sent })

        // Sealed payload also carries our bidirectionally signed Nostr binding for automatic discovery.
        let sentPayload = try #require(context.confirmedNostrSends.first?.payload)
        let sentEnvelope = try #require(GroupMessageEnvelope.decode(sentPayload))
        let opened = try GroupCrypto.openMessage(sentEnvelope, key: groupKey)
        #expect(opened.senderNostrPubkeyHex == ownNostr.publicKeyHex.lowercased())
    }

    @Test
    func relayRejectionThenMeshReturnKeepsOneGroupMessageAndPreservesRelayFanout() throws {
        let sender = MockChatGroupContext(identity: me)
        let outbox = GroupOutboxStore(keychain: MockKeychain(), persistsToDisk: false)
        sender.groupOutboxStore = outbox
        let group = myGroup(in: sender, others: [member], withNostrKey: true)
        let sending = ChatGroupCoordinator(context: sender)
        let receiver = MockChatGroupContext(identity: member)
        #expect(receiver.groupStore.upsert(group, key: groupKey))
        let receiving = ChatGroupCoordinator(context: receiver)

        var relayReply: (@MainActor (Bool) -> Void)?
        sender.confirmedNostrHandler = { _, _, reply in relayReply = reply }
        sending.sendGroupMessage("back on the trail", to: group.peerID)
        let entry = try #require(outbox.entries.first)
        #expect(sender.appendedMessages.first?.message.deliveryStatus == .sending)
        sender.dmRelayConnected = false
        let reject = try #require(relayReply)
        reject(false)
        sender.connectedFingerprints.insert(member.fingerprint)
        sending.flushPendingMeshDeliveries()
        sending.flushPendingMeshDeliveries()
        #expect(sender.broadcastedGroupPayloads == [entry.payload, entry.payload])
        #expect(outbox.entries.first?.hadMeshDelivery == true)
        #expect(outbox.entries.first?.pendingMemberFingerprints == [member.fingerprint])
        #expect(sender.deliveryStatusUpdates.contains { $0.messageID == entry.messageID && $0.status == .sent })
        receiving.handleGroupMessagePayload(entry.payload, timestamp: Date())

        sender.dmRelayConnected = true
        sender.confirmedNostrHandler = { payload, _, reply in
            receiving.handleGroupMessagePayload(payload, timestamp: Date(), viaNostr: true)
            reply(true)
        }
        sending.flushPendingNostrDeliveries()
        #expect(outbox.entries.isEmpty)
        #expect(receiver.privateMessages(for: group.peerID).map(\.id) == [entry.messageID])
        #expect(receiver.notifiedMessages.count == 1)
    }

    @Test
    func targetedGroupMessageWaitsForInviteAndUsesTheSameIDOnMesh() throws {
        let receiver = MockChatGroupContext(identity: me)
        receiver.fingerprintsByPeerID[creator.peerID] = creator.fingerprint
        let coordinator = ChatGroupCoordinator(context: receiver)
        let groupPeerID = PeerID(groupID: groupID)
        let payload = try GroupCrypto.sealMessage(
            content: "arrived before invite", messageID: "before-invite",
            senderNickname: creator.nickname, senderSigningKey: creator.member.signingKey,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000), groupID: groupID,
            epoch: joinedEpoch, key: groupKey, sign: creator.sign
        )
        #expect(!coordinator.handleGroupMessagePayload(payload, timestamp: Date(), viaNostr: true))
        #expect(!coordinator.handleGroupMessagePayload(payload, timestamp: Date(), viaNostr: true))
        #expect(receiver.privateMessages(for: groupPeerID).isEmpty)
        let state = try creatorState(epoch: joinedEpoch, members: [creator.member, me.member], key: groupKey)
        coordinator.handleGroupInvitePayload(from: creator.peerID, payload: state)
        #expect(receiver.privateMessages(for: groupPeerID).map(\.id) == ["before-invite"])
        coordinator.handleGroupMessagePayload(payload, timestamp: Date())
        #expect(receiver.privateMessages(for: groupPeerID).count == 1)
    }

    @Test
    func stateStaysPendingUntilTheRelayAcceptsTheCurrentRotation() throws {
        let context = MockChatGroupContext(identity: creator)
        let clock = GroupRetryClock()
        let coordinator = ChatGroupCoordinator(context: context, now: { clock.date }, scheduleRetry: clock.schedule)
        context.cryptoIdentitiesByPeerID[member.peerID] = (member.fingerprint, member.member.signingKey)
        context.peerNicknamesByPeerID[member.peerID] = member.nickname
        context.nostrPubkeyHexByFingerprint[member.fingerprint] = String(repeating: "a1", count: 32)

        var replies: [@MainActor (Bool) -> Void] = []
        context.confirmedStateHandler = { _, _, _, reply in replies.append(reply) }
        _ = coordinator.createGroup(named: "remote", initialMemberPeerIDs: [member.peerID])
        let group = try #require(context.groupStore.groups.first)
        func pending() -> GroupStore.PendingKeyDelivery? {
            context.groupStore.pendingKeyDelivery(groupID: group.groupID, memberFingerprint: member.fingerprint)
        }
        coordinator.flushPendingNostrDeliveries()
        try #require(replies.count == 1)
        #expect(pending()?.kind == .invite)
        replies[0](false)
        #expect(pending()?.kind == .invite)
        coordinator.flushPendingNostrDeliveries()
        clock.advance(by: 14)
        #expect(replies.count == 1)
        clock.advance(by: 1)
        try #require(replies.count == 2)
        #expect(coordinator.promoteCoAdmin(fingerprint: member.fingerprint, in: group.peerID))
        try #require(replies.count == 3)
        replies[1](true)
        #expect(pending()?.epoch == group.epoch + 1)
        replies[2](true)
        #expect(pending() == nil)
    }

    @Test
    func keyRetriesHonorEachRecipientsDeadlineAndAllowEarlierChatRetry() throws {
        let context = MockChatGroupContext(identity: me)
        context.groupOutboxStore = GroupOutboxStore(keychain: MockKeychain(), persistsToDisk: false)
        let group = myGroup(in: context, others: [creator, member], withNostrKey: true)
        let clock = GroupRetryClock()
        let coordinator = ChatGroupCoordinator(context: context, now: { clock.date }, scheduleRetry: clock.schedule)
        var attempts: [String: Int] = [:]
        context.confirmedStateHandler = { _, _, target, reply in
            attempts[target.fingerprint, default: 0] += 1
            let acceptsOn = target.fingerprint == self.creator.fingerprint ? 3 : 2
            reply(attempts[target.fingerprint] == acceptsOn)
        }

        context.groupStore.recordPendingKeyDelivery(groupID: group.groupID, memberFingerprint: creator.fingerprint, kind: .invite, epoch: group.epoch)
        coordinator.flushPendingNostrDeliveries()
        clock.advance(by: 15)
        #expect(attempts == [creator.fingerprint: 2]) // creator's next attempt is due at 45s

        clock.advance(by: 1)
        context.groupStore.recordPendingKeyDelivery(groupID: group.groupID, memberFingerprint: member.fingerprint, kind: .invite, epoch: group.epoch)
        coordinator.flushPendingNostrDeliveries()
        var acceptsChat = false
        context.confirmedNostrHandler = { _, _, reply in reply(acceptsChat) }
        coordinator.sendGroupMessage("on the trail", to: group.peerID)
        #expect(attempts == [creator.fingerprint: 2, member.fingerprint: 1])
        #expect(context.confirmedNostrSends.count == 2)
        acceptsChat = true

        clock.advance(by: 14)
        #expect(context.confirmedNostrSends.count == 2)
        clock.advance(by: 1)
        #expect(context.confirmedNostrSends.count == 4)
        #expect(context.groupOutboxStore?.entries.isEmpty == true)
        #expect(attempts == [creator.fingerprint: 2, member.fingerprint: 2])
        clock.advance(by: 14)
        #expect(attempts == [creator.fingerprint: 3, member.fingerprint: 2])
        #expect(context.groupStore.pendingKeyDeliveries(forGroupID: group.groupID).isEmpty)
    }

    enum Recovery: CaseIterable, Sendable { case reconnect, restart, newAddress }

    @Test(arguments: Recovery.allCases)
    func exhaustedKeyResumesWhenDeliveryConditionsChange(recovery: Recovery) throws {
        let context = MockChatGroupContext(identity: me)
        let group = myGroup(in: context, others: [member], withNostrKey: true)
        let clock = GroupRetryClock()
        var coordinator = ChatGroupCoordinator(context: context, now: { clock.date }, scheduleRetry: clock.schedule)
        context.groupStore.recordPendingKeyDelivery(groupID: group.groupID, memberFingerprint: member.fingerprint, kind: .keyUpdate, epoch: group.epoch)
        var attempts = 0
        var accepts = false
        context.confirmedStateHandler = { _, _, _, reply in attempts += 1; reply(accepts) }
        coordinator.flushPendingNostrDeliveries()
        clock.advance(by: 2 * 3600)
        for _ in 0..<3 { coordinator.flushPendingNostrDeliveries() }
        #expect(attempts == GroupOutboxStore.maxSendAttempts)
        #expect(context.groupStore.hasPendingKeyDeliveries(forMemberFingerprint: member.fingerprint))

        accepts = true
        switch recovery {
        case .restart:
            coordinator = ChatGroupCoordinator(context: context, now: { clock.date }, scheduleRetry: clock.schedule)
        case .newAddress:
            context.nostrPubkeyHexByFingerprint[member.fingerprint] = String(repeating: "f1", count: 32)
        case .reconnect:
            context.dmRelayConnected = false
            coordinator.didDisconnectNostrRelay()
            coordinator.flushPendingNostrDeliveries()
            #expect(attempts == GroupOutboxStore.maxSendAttempts)
            context.dmRelayConnected = true
        }
        coordinator.flushPendingNostrDeliveries()
        #expect(attempts == GroupOutboxStore.maxSendAttempts + 1)
        #expect(context.groupStore.pendingKeyDeliveries(forGroupID: group.groupID).isEmpty)
    }

    @Test
    func acknowledgementFromReplacedNostrAddressLeavesKeyPending() throws {
        let context = MockChatGroupContext(identity: me)
        let group = myGroup(in: context, others: [member], withNostrKey: true)
        let coordinator = ChatGroupCoordinator(context: context)
        var replies: [@MainActor (Bool) -> Void] = []
        context.confirmedStateHandler = { _, _, _, reply in replies.append(reply) }
        context.groupStore.recordPendingKeyDelivery(groupID: group.groupID, memberFingerprint: member.fingerprint, kind: .invite, epoch: group.epoch)
        coordinator.flushPendingNostrDeliveries()
        try #require(replies.count == 1)
        let replacement = String(repeating: "f1", count: 32)
        context.nostrPubkeyHexByFingerprint[member.fingerprint] = replacement
        replies[0](true)
        #expect(context.groupStore.hasPendingKeyDeliveries(forMemberFingerprint: member.fingerprint))
        coordinator.flushPendingNostrDeliveries()
        try #require(replies.count == 2)
        #expect(context.sentNostrInvitesByPubkey.last?.pubkeyHex == replacement)
        replies[1](true)
        #expect(!context.groupStore.hasPendingKeyDeliveries(forMemberFingerprint: member.fingerprint))
    }

    @Test
    func returningMeshMemberAndRemovedMemberHaveNoFurtherKeyRetries() throws {
        let context = MockChatGroupContext(identity: me)
        let group = myGroup(in: context, others: [creator, member], withNostrKey: true)
        let clock = GroupRetryClock()
        let coordinator = ChatGroupCoordinator(context: context, now: { clock.date }, scheduleRetry: clock.schedule)
        var recipients: [String] = []
        context.confirmedStateHandler = { _, _, target, reply in recipients.append(target.fingerprint); reply(false) }
        for target in [creator, member] {
            context.groupStore.recordPendingKeyDelivery(groupID: group.groupID, memberFingerprint: target.fingerprint, kind: .invite, epoch: group.epoch)
        }
        coordinator.flushPendingNostrDeliveries()
        context.connectedFingerprints.insert(creator.fingerprint)
        context.fingerprintsByPeerID[creator.peerID] = creator.fingerprint
        coordinator.replayPendingGroupKeyUpdates(forFingerprint: creator.fingerprint, peerID: creator.peerID)
        #expect(context.meshInvites.count == 1)
        clock.advance(by: 15)
        #expect(recipients.filter { $0 == creator.fingerprint }.count == 1)
        #expect(recipients.filter { $0 == member.fingerprint }.count == 2)

        guard case .success = coordinator.removeMember(fingerprint: member.fingerprint, from: group.peerID) else {
            Issue.record("Member removal failed")
            return
        }
        let countAfterRotation = recipients.count
        clock.advance(by: 60)
        #expect(recipients.count == countAfterRotation)
        #expect(context.groupStore.pendingKeyDeliveries(forGroupID: group.groupID).isEmpty)
    }

    @Test
    func keySyncFromNostrNoiseAliasRepliesViaRelayWhenMeshIsOffline() throws {
        let context = MockChatGroupContext(identity: me)
        let coordinator = ChatGroupCoordinator(context: context)
        let group = myGroup(in: context, others: [member], withNostrKey: true)
        let alias = PeerID(hexData: Data(repeating: 0x44, count: 32))
        context.fingerprintsByPeerID[alias] = member.fingerprint
        var stateReplies: [Data] = []
        context.confirmedStateHandler = { payload, _, _, reply in stateReplies.append(payload); reply(true) }
        let request = try #require(GroupKeySyncRequestPayload.makeSigned(
            groupID: group.groupID, currentEpoch: group.epoch, observedEpoch: group.epoch,
            requesterFingerprint: member.fingerprint, timestampMs: UInt64(Date().timeIntervalSince1970 * 1000), sign: member.sign
        ))
        let payload = try #require(request.encode())
        coordinator.handleGroupKeyUpdatePayload(from: alias, payload: payload)
        #expect(context.meshKeyUpdates.isEmpty)
        let state = try #require(stateReplies.first.flatMap(GroupStatePayload.decode))
        #expect(state.key == groupKey)
        #expect(state.epoch == group.epoch)
    }

    @Test
    func incomingGroupMessageLearnsMemberNostrPubkeyAndFlushesQueuedMessages() throws {
        let (context, coordinator, joined) = try makeJoinedGroup()
        context.groupOutboxStore = GroupOutboxStore(keychain: MockKeychain(), persistsToDisk: false)
        context.dmRelayConnected = true

        // Neither creator nor member has a Nostr pubkey yet (BLE-formed group).
        coordinator.sendGroupMessage("hello over ble", to: joined.peerID)
        let echoed = try #require(context.appendedMessages.last?.message)
        #expect(echoed.deliveryStatus == .sending)
        #expect(context.confirmedNostrSends.isEmpty)
        #expect(context.groupOutboxStore?.entries.count == 1)

        // Member sends a message containing their bidirectionally signed Nostr binding.
        let memberNostr = try NostrIdentity.generate()
        let learnedMemberHex = memberNostr.publicKeyHex.lowercased()
        let memberBinding = try #require(GroupCrypto.makeSignedNostrBinding(
            senderSigningKey: member.member.signingKey,
            nostrIdentity: memberNostr,
            signWithEd25519: member.sign
        ))
        let incomingPayload = try GroupCrypto.sealMessage(
            content: "hey!",
            messageID: "member-hello-1",
            senderNickname: member.nickname,
            senderSigningKey: member.member.signingKey,
            senderNostrBinding: memberBinding,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
            groupID: joined.groupID,
            epoch: joined.epoch,
            key: groupKey,
            sign: member.sign
        )
        coordinator.handleGroupMessagePayload(incomingPayload, timestamp: Date())

        // Roster learned member's Nostr key AND immediately flushed the queued message to them.
        let updatedGroup = try #require(context.groupStore.group(withID: joined.groupID))
        let updatedMember = try #require(updatedGroup.members.first { $0.fingerprint == member.fingerprint })
        #expect(updatedMember.nostrPubkeyHex == learnedMemberHex)
        #expect(context.confirmedNostrSends.map(\.pubkeyHex) == [learnedMemberHex])
        #expect(context.deliveryStatusUpdates.contains { $0.messageID == echoed.id && $0.status == .sent })
    }

    @Test
    func nonFavoriteCreatorNostrKeyUpdateIsAcceptedAndPreservesLearnedRoutes() throws {
        let context = MockChatGroupContext(identity: me)
        let coordinator = ChatGroupCoordinator(context: context)
        let creatorNostrHex = String(repeating: "cc", count: 32)
        let learnedMemberHex = String(repeating: "dd", count: 32)

        var creatorMember = creator.member
        creatorMember.nostrPubkeyHex = creatorNostrHex
        var otherMember = member.member
        otherMember.nostrPubkeyHex = learnedMemberHex

        let initialGroup = BitchatGroup(
            groupID: groupID,
            name: "kooks",
            epoch: 1,
            members: [creatorMember, otherMember, me.member],
            creatorFingerprint: creator.fingerprint
        )
        #expect(context.groupStore.upsert(initialGroup, key: groupKey))

        // Creator sends epoch 2 over Nostr (not in local favorites, so only `senderNostrPubkeyHex` resolves).
        let nostrSenderPeerID = PeerID(nostr_: creatorNostrHex)
        context.senderNostrPubkeysByPeerID[nostrSenderPeerID] = creatorNostrHex
        let rotatedKey = Data(repeating: 0x77, count: 32)
        // Incoming state omits `member`'s learned Nostr key — it must be preserved.
        let updatePayload = try creatorState(
            epoch: 2,
            members: [creatorMember, member.member, me.member],
            key: rotatedKey
        )
        coordinator.handleGroupKeyUpdatePayload(from: nostrSenderPeerID, payload: updatePayload)

        let updated = try #require(context.groupStore.group(withID: groupID))
        #expect(updated.epoch == 2)
        #expect(context.groupStore.key(forGroupID: groupID) == rotatedKey)
        #expect(updated.members.first(where: { $0.fingerprint == member.fingerprint })?.nostrPubkeyHex == learnedMemberHex)
    }

    @Test
    func inviteMember_usesLearnedNostrContactRouteWhenPeerIsOfflineAndNotFavorite() throws {
        let context = MockChatGroupContext(identity: creator)
        let coordinator = ChatGroupCoordinator(context: context)
        let contactNostrHex = String(repeating: "ef", count: 32)
        let contactPeerID = PeerID(str: String(member.fingerprint.prefix(16)))

        // Contact is offline on BLE and NOT a mutual favorite (`nostrReachablePeerID` is nil),
        // only known via learned contact route (`nostrPubkeyHex(forFingerprint:)`).
        context.cryptoIdentitiesByPeerID[contactPeerID] = (member.fingerprint, member.member.signingKey)
        context.peerNicknamesByPeerID[contactPeerID] = member.nickname
        context.nostrPubkeyHexByFingerprint[member.fingerprint] = contactNostrHex

        let result = coordinator.createGroup(named: "offline-crew", initialMemberPeerIDs: [contactPeerID])
        if case .error(let msg) = result {
            Issue.record("Expected createGroup with learned Nostr contact to succeed, got error: \(msg)")
        }

        let created = try #require(context.groupStore.groups.first)
        #expect(created.members.contains { $0.fingerprint == member.fingerprint && $0.nostrPubkeyHex == contactNostrHex })
        #expect(context.sentNostrInvitesByPubkey.map(\.pubkeyHex) == [contactNostrHex])
    }

    @Test
    func createGroupShowsEachFailedInitialInviteInTheNewGroupChat() throws {
        let context = MockChatGroupContext(identity: creator)
        let coordinator = ChatGroupCoordinator(context: context)
        // Known identity, but no mesh link and no Nostr key (it left Bluetooth range).
        let gone = TestIdentity(seed: 0xB3, nickname: "gone")
        context.cryptoIdentitiesByPeerID[gone.peerID] = (gone.fingerprint, gone.member.signingKey)
        context.peerNicknamesByPeerID[gone.peerID] = gone.nickname
        // Reachable over Nostr, so this invite succeeds.
        context.cryptoIdentitiesByPeerID[member.peerID] = (member.fingerprint, member.member.signingKey)
        context.peerNicknamesByPeerID[member.peerID] = member.nickname
        context.nostrPubkeyHexByFingerprint[member.fingerprint] = String(repeating: "a1", count: 32)
        // No verified identity at all.
        let unknown = TestIdentity(seed: 0xB4, nickname: "unknown")
        context.peerNicknamesByPeerID[unknown.peerID] = unknown.nickname

        let result = coordinator.createGroup(
            named: "crew",
            initialMemberPeerIDs: [gone.peerID, member.peerID, unknown.peerID]
        )

        guard case .success = result else {
            Issue.record("Expected the group to be created, got \(result)")
            return
        }
        let group = try #require(context.groupStore.groups.first)
        #expect(Set(group.members.map(\.fingerprint)) == [creator.fingerprint, member.fingerprint])
        let expected = [
            String(format: String(localized: "system.group.peer_not_connected"), locale: .current, gone.nickname),
            String(format: String(localized: "system.group.peer_identity_unknown"), locale: .current, unknown.nickname)
        ]
        #expect(context.localPrivateSystemMessages.map(\.content) == expected)
        #expect(context.localPrivateSystemMessages.allSatisfy { $0.peerID == group.peerID })
        #expect(context.systemMessages.isEmpty)
    }

    @Test
    func groupOutbox_countsFailuresPerRecipientSoLargeGroupSurvivesTransientRelayOutage() throws {
        let context = MockChatGroupContext(identity: me)
        let outbox = GroupOutboxStore(keychain: MockKeychain(), persistsToDisk: false)
        context.groupOutboxStore = outbox
        context.dmRelayConnected = true

        // 10 offline Nostr recipients (> maxSendAttempts == 8).
        var rosterMembers: [GroupMember] = [me.member]
        for idx in 1...10 {
            let fp = String(format: "%064x", idx)
            let pubkeyHex = String(format: "%064x", 0x100 + idx)
            let signingKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
            rosterMembers.append(GroupMember(
                fingerprint: fp,
                signingKey: signingKey,
                nickname: "peer\(idx)",
                nostrPubkeyHex: pubkeyHex
            ))
        }
        let largeGroup = BitchatGroup(
            groupID: groupID,
            name: "big-crew",
            epoch: 1,
            members: rosterMembers,
            creatorFingerprint: me.fingerprint
        )
        #expect(context.groupStore.upsert(largeGroup, key: groupKey))

        // First fan-out transiently fails for all 10 recipients.
        var relayAccepts = false
        context.confirmedNostrHandler = { _, _, completion in
            completion(relayAccepts)
        }

        let coordinator = ChatGroupCoordinator(context: context)
        coordinator.sendGroupMessage("hello all ten!", to: largeGroup.peerID)

        // All 10 attempted once -> NONE dropped (previously the 8th failure dropped the entire entry!).
        #expect(context.confirmedNostrSends.count == 10)
        let remaining = try #require(outbox.entries.first)
        #expect(remaining.pendingMemberFingerprints.count == 10)
        #expect(remaining.attemptsByMember.values.allSatisfy { $0 == 1 })
        #expect(!context.deliveryStatusUpdates.contains {
            if case .failed = $0.status { return true }
            return false
        })

        // Next retry succeeds -> all 10 confirm and entry clears cleanly.
        relayAccepts = true
        coordinator.flushPendingNostrDeliveries()
        #expect(outbox.entries.isEmpty)
        #expect(context.deliveryStatusUpdates.contains { $0.status == .sent })
    }

    @Test
    func crewCheckIn_tracksActualTransportAvailabilityAndTransitionsToFailedWhenUndelivered() throws {
        let context = MockChatGroupContext(identity: me)
        let outbox = GroupOutboxStore(keychain: MockKeychain(), persistsToDisk: false)
        context.groupOutboxStore = outbox
        context.dmRelayConnected = false

        let peerPubkey = String(repeating: "ab", count: 32)
        let peerMember = GroupMember(
            fingerprint: member.fingerprint,
            signingKey: member.member.signingKey,
            nickname: member.nickname,
            nostrPubkeyHex: peerPubkey
        )
        let crewGroup = BitchatGroup(
            groupID: groupID,
            name: "trail-crew",
            epoch: 1,
            members: [me.member, peerMember],
            creatorFingerprint: me.fingerprint,
            crewModeEnabled: true
        )
        #expect(context.groupStore.upsert(crewGroup, key: groupKey))

        let coordinator = ChatGroupCoordinator(context: context)
        // Nobody connected over BLE and DM relay offline -> SOS must NOT falsely report `.sent`!
        coordinator.sendCrewCheckIn(.sos, to: crewGroup.peerID)

        let appended = try #require(context.appendedMessages.last?.message)
        #expect(appended.deliveryStatus == .sending)
        let queued = try #require(outbox.entries.first)
        #expect(queued.hadMeshDelivery == false)

        // When the outbox entry expires without delivery, the SOS check-in transitions to `.failed`
        coordinator.flushPendingNostrDeliveries(now: queued.createdAt.addingTimeInterval(GroupOutboxStore.messageTTLSeconds + 1))
        #expect(outbox.entries.isEmpty)
        #expect(context.deliveryStatusUpdates.contains { update in
            if update.messageID == appended.id, case .failed = update.status {
                return true
            }
            return false
        })
    }

    // MARK: Group send start status and outbox drops

    /// A group I created. `others` are the other members; `withNostrKey`
    /// gives each of them a Nostr pubkey in the roster that this device also
    /// maps to them itself, as from a favorite, so it may send them the
    /// group key over Nostr.
    private func myGroup(
        in context: MockChatGroupContext,
        others: [TestIdentity],
        withNostrKey: Bool
    ) -> BitchatGroup {
        let otherMembers = others.enumerated().map { index, identity -> GroupMember in
            var rosterEntry = identity.member
            if withNostrKey {
                let pubkeyHex = String(repeating: String(format: "%02x", 0x50 + index), count: 32)
                rosterEntry.nostrPubkeyHex = pubkeyHex
                context.nostrPubkeyHexByFingerprint[identity.fingerprint] = pubkeyHex
            }
            return rosterEntry
        }
        let group = BitchatGroup(
            groupID: groupID,
            name: "trail crew",
            epoch: 1,
            members: [me.member] + otherMembers,
            creatorFingerprint: me.fingerprint
        )
        #expect(context.groupStore.upsert(group, key: groupKey))
        return group
    }

    @Test
    func groupSendStartsSendingWheneverNoMemberIsOnMesh() throws {
        struct Case {
            let name: String
            let others: [TestIdentity]
            let withNostrKey: Bool
            let onMesh: Set<String>
            let hasOutbox: Bool
            let expected: DeliveryStatus
        }
        let cases = [
            Case(name: "no member on mesh, no Nostr key", others: [creator, member], withNostrKey: false, onMesh: [], hasOutbox: true, expected: .sending),
            Case(name: "no member on mesh, Nostr keys", others: [creator, member], withNostrKey: true, onMesh: [], hasOutbox: true, expected: .sending),
            Case(name: "a member on mesh, no Nostr key", others: [creator, member], withNostrKey: false, onMesh: [member.fingerprint], hasOutbox: true, expected: .sent),
            Case(name: "a member on mesh, Nostr keys", others: [creator, member], withNostrKey: true, onMesh: [member.fingerprint], hasOutbox: true, expected: .sent),
            Case(name: "nobody else in the group", others: [], withNostrKey: false, onMesh: [], hasOutbox: true, expected: .sent),
            Case(name: "no outbox store", others: [creator, member], withNostrKey: true, onMesh: [], hasOutbox: false, expected: .sent)
        ]
        for testCase in cases {
            let context = MockChatGroupContext(identity: me)
            if testCase.hasOutbox {
                context.groupOutboxStore = GroupOutboxStore(keychain: MockKeychain(), persistsToDisk: false)
            }
            context.dmRelayConnected = false
            context.connectedFingerprints = testCase.onMesh
            let group = myGroup(in: context, others: testCase.others, withNostrKey: testCase.withNostrKey)

            ChatGroupCoordinator(context: context).sendGroupMessage("hi", to: group.peerID)

            let echoed = try #require(context.appendedMessages.last?.message)
            #expect(echoed.deliveryStatus == testCase.expected, "\(testCase.name)")
        }
    }

    @Test
    func outboxPruneReportsUnconfirmedEntriesWhosePendingMembersAllLeftTheRoster() {
        let now = Date()
        func entry(_ messageID: String, pending: Set<String>, meshAtSend: Bool = false) -> GroupOutboxStore.Entry {
            GroupOutboxStore.Entry(
                groupID: groupID,
                messageID: messageID,
                payload: Data([1]),
                pendingMemberFingerprints: pending,
                hadMeshDeliveryAtSend: meshAtSend,
                createdAt: now
            )
        }
        let outbox = GroupOutboxStore(keychain: MockKeychain(), persistsToDisk: false)
        outbox.enqueue(entry("unconfirmed", pending: ["a", "b"]))
        outbox.enqueue(entry("mesh-at-send", pending: ["a", "b"], meshAtSend: true))
        outbox.enqueue(entry("relay-confirmed", pending: ["a", "b", "c"]))
        outbox.markDelivered(messageID: "relay-confirmed", groupID: groupID, memberFingerprint: "c")
        outbox.enqueue(entry("one-member-left", pending: ["a", "d"]))

        // Only "d" is still in the roster, well before the TTL.
        let failed = outbox.prune(now: now.addingTimeInterval(60), validMembersByGroupID: [groupID: ["d"]])

        #expect(failed.map(\.messageID) == ["unconfirmed"])
        #expect(outbox.entries.map(\.messageID) == ["one-member-left"])
        #expect(outbox.entries.first?.pendingMemberFingerprints == ["d"])

        // A removed group is still dropped silently: its chat is removed too.
        let removedGroupOutbox = GroupOutboxStore(keychain: MockKeychain(), persistsToDisk: false)
        removedGroupOutbox.enqueue(entry("group-gone", pending: ["a"]))
        #expect(removedGroupOutbox.prune(now: now.addingTimeInterval(60), validMembersByGroupID: [:]).isEmpty)
        #expect(removedGroupOutbox.entries.isEmpty)
    }

    @Test
    func pendingMessageFromBeforeARotationIsNotRebroadcastOrReportedAsSent() throws {
        let context = MockChatGroupContext(identity: me)
        context.groupOutboxStore = GroupOutboxStore(keychain: MockKeychain(), persistsToDisk: false)
        context.dmRelayConnected = false
        let original = myGroup(in: context, others: [member, creator], withNostrKey: true)
        let coordinator = ChatGroupCoordinator(context: context)
        coordinator.sendGroupMessage("before rotation", to: original.peerID)
        let messageID = try #require(context.appendedMessages.last?.message.id)
        _ = coordinator.removeMember(fingerprint: member.fingerprint, from: original.peerID)
        context.connectedFingerprints.insert(creator.fingerprint)
        context.dmRelayConnected = true
        coordinator.flushPendingNostrDeliveries()
        #expect(context.broadcastedGroupPayloads.count == 1)
        #expect(context.confirmedNostrSends.isEmpty)
        #expect(context.groupOutboxStore?.entries.isEmpty == true)
        #expect(context.deliveryStatusUpdates.contains { update in
            if case .failed = update.status { return update.messageID == messageID }
            return false
        })
    }

    @Test
    func removingEveryPendingMemberMarksAnUnconfirmedGroupMessageFailed() throws {
        let context = MockChatGroupContext(identity: me)
        let outbox = GroupOutboxStore(keychain: MockKeychain(), persistsToDisk: false)
        context.groupOutboxStore = outbox
        context.dmRelayConnected = false
        let group = myGroup(in: context, others: [member], withNostrKey: true)
        let coordinator = ChatGroupCoordinator(context: context)

        coordinator.sendGroupMessage("are you there?", to: group.peerID)
        let echoed = try #require(context.appendedMessages.last?.message)
        #expect(echoed.deliveryStatus == .sending)

        // Before any relay OK, I remove the only other member.
        guard case .success = coordinator.removeMember(fingerprint: member.fingerprint, from: group.peerID) else {
            Issue.record("Expected removeMember to succeed")
            return
        }
        coordinator.flushPendingNostrDeliveries()

        #expect(outbox.entries.isEmpty)
        #expect(context.confirmedNostrSends.isEmpty)
        #expect(context.deliveryStatusUpdates.contains { update in
            if update.messageID == echoed.id, case .failed = update.status {
                return true
            }
            return false
        })
    }

    @Test
    func crewLocationBeaconsAndLocationCheckInsNeverPersistToGroupOutbox() throws {
        let me = TestIdentity(seed: 0x31, nickname: "me")
        let member = TestIdentity(seed: 0x32, nickname: "teammate")
        let context = MockChatGroupContext(identity: me)
        let outbox = GroupOutboxStore(keychain: MockKeychain(), persistsToDisk: false)
        context.groupOutboxStore = outbox
        context.dmRelayConnected = false

        let peerPubkey = String(repeating: "cd", count: 32)
        let peerMember = GroupMember(
            fingerprint: member.fingerprint,
            signingKey: member.member.signingKey,
            nickname: member.nickname,
            nostrPubkeyHex: peerPubkey
        )
        let crewGroup = BitchatGroup(
            groupID: groupID,
            name: "trail-crew",
            epoch: 1,
            members: [me.member, peerMember],
            creatorFingerprint: me.fingerprint,
            crewModeEnabled: true
        )
        #expect(context.groupStore.upsert(crewGroup, key: groupKey))

        let coordinator = ChatGroupCoordinator(context: context)
        let beacon = CrewLocationBeacon(
            latitude: 37.7749,
            longitude: -122.4194,
            accuracyMeters: 10,
            headingDegrees: 90,
            batteryPercent: 85,
            ttlSeconds: 1800
        )

        coordinator.sendCrewLocationBeacon(beacon, to: crewGroup.peerID)
        #expect(outbox.entries.isEmpty)
        #expect(context.broadcastedGroupPayloads.count == 1)

        // Offline + no mesh connected -> location check-in must report `.failed`, never `.sent`,
        // and must NOT persist coordinates to the durable outbox.
        coordinator.sendCrewCheckIn(.sos, location: beacon, to: crewGroup.peerID)
        #expect(outbox.entries.isEmpty)
        #expect(context.broadcastedGroupPayloads.count == 2)
        let offlineCheckIn = try #require(context.appendedMessages.last?.message)
        if case .failed = offlineCheckIn.deliveryStatus {
            // Expected
        } else {
            Issue.record("Expected offline location check-in to fail, got \(offlineCheckIn.deliveryStatus)")
        }

        // Online + relay rejects -> starts `.sending`, transitions to `.failed` on rejection, RAM-only.
        context.dmRelayConnected = true
        var pendingCallbacks: [@MainActor (Bool) -> Void] = []
        context.confirmedNostrHandler = { _, _, completion in
            pendingCallbacks.append(completion)
        }
        coordinator.sendCrewCheckIn(.safe, location: beacon, to: crewGroup.peerID)
        #expect(outbox.entries.isEmpty)
        let rejectedCheckIn = try #require(context.appendedMessages.last?.message)
        #expect(rejectedCheckIn.deliveryStatus == .sending)
        #expect(pendingCallbacks.count == 1)
        pendingCallbacks.removeFirst()(false)
        #expect(context.deliveryStatusUpdates.contains { update in
            if update.messageID == rejectedCheckIn.id, case .failed = update.status {
                return true
            }
            return false
        })

        // Online + relay accepts -> starts `.sending`, transitions to `.sent` on confirmation, RAM-only.
        coordinator.sendCrewCheckIn(.moving, location: beacon, to: crewGroup.peerID)
        #expect(outbox.entries.isEmpty)
        let confirmedCheckIn = try #require(context.appendedMessages.last?.message)
        #expect(confirmedCheckIn.deliveryStatus == .sending)
        #expect(pendingCallbacks.count == 1)
        pendingCallbacks.removeFirst()(true)
        #expect(context.deliveryStatusUpdates.contains { update in
            update.messageID == confirmedCheckIn.id && update.status == .sent
        })
    }

    @Test
    func concurrentCoAdminRotationsAtSameEpochConvergeDeterministicallyRegardlessOfArrivalOrder() throws {
        let alice = TestIdentity(seed: 0xA1, nickname: "alice")
        let bob = TestIdentity(seed: 0xB2, nickname: "bob")
        let carol = TestIdentity(seed: 0xC3, nickname: "carol")
        let dave = TestIdentity(seed: 0xD4, nickname: "dave")

        let baseKey = Data(repeating: 0x10, count: 32)
        let baseGroup = BitchatGroup(
            groupID: groupID,
            name: "trail-crew",
            epoch: 1,
            members: [alice.member, bob.member, carol.member, dave.member],
            creatorFingerprint: alice.fingerprint,
            adminFingerprints: [alice.fingerprint, bob.fingerprint],
            crewModeEnabled: true
        )

        // Two distinct epoch-2 keys produced concurrently by Alice and Bob while disconnected
        let keyA = Data(repeating: 0x20, count: 32)
        let keyB = Data(repeating: 0x90, count: 32)
        let winningKey = keyA.lexicographicallyPrecedes(keyB) ? keyA : keyB

        let groupA = BitchatGroup(
            groupID: groupID,
            name: "trail-crew-a",
            epoch: 2,
            members: [alice.member, bob.member, carol.member, dave.member],
            creatorFingerprint: alice.fingerprint,
            adminFingerprints: [alice.fingerprint, bob.fingerprint],
            crewModeEnabled: true
        )
        let groupB = BitchatGroup(
            groupID: groupID,
            name: "trail-crew-b",
            epoch: 2,
            members: [alice.member, bob.member, carol.member, dave.member],
            creatorFingerprint: alice.fingerprint,
            adminFingerprints: [alice.fingerprint, bob.fingerprint],
            crewModeEnabled: true
        )

        let payloadA = try #require(GroupStatePayload.makeSigned(
            group: groupA,
            key: keyA,
            signerFingerprint: alice.fingerprint,
            sign: alice.sign
        )?.encode())
        let payloadB = try #require(GroupStatePayload.makeSigned(
            group: groupB,
            key: keyB,
            signerFingerprint: bob.fingerprint,
            sign: bob.sign
        )?.encode())

        func makeNode(identity: TestIdentity, initialGroup: BitchatGroup, initialKey: Data) -> (MockChatGroupContext, ChatGroupCoordinator) {
            let ctx = MockChatGroupContext(identity: identity)
            _ = ctx.groupStore.upsert(initialGroup, key: initialKey)
            ctx.fingerprintsByPeerID[alice.peerID] = alice.fingerprint
            ctx.fingerprintsByPeerID[bob.peerID] = bob.fingerprint
            return (ctx, ChatGroupCoordinator(context: ctx))
        }

        // Alice already holds A and receives B; Bob already holds B and receives A
        let (aliceCtx, aliceCoord) = makeNode(identity: alice, initialGroup: groupA, initialKey: keyA)
        let (bobCtx, bobCoord) = makeNode(identity: bob, initialGroup: groupB, initialKey: keyB)
        // Carol receives A then B; Dave receives B then A
        let (carolCtx, carolCoord) = makeNode(identity: carol, initialGroup: baseGroup, initialKey: baseKey)
        let (daveCtx, daveCoord) = makeNode(identity: dave, initialGroup: baseGroup, initialKey: baseKey)

        bobCtx.groupOutboxStore = GroupOutboxStore(keychain: MockKeychain(), persistsToDisk: false)
        bobCoord.sendGroupMessage("under the losing key", to: groupB.peerID)
        let obsolete = try #require(bobCtx.groupOutboxStore?.entries.first)
        aliceCoord.handleGroupKeyUpdatePayload(from: bob.peerID, payload: payloadB)
        bobCoord.handleGroupKeyUpdatePayload(from: alice.peerID, payload: payloadA)
        #expect(bobCtx.groupOutboxStore?.entries.isEmpty == true)
        #expect(bobCtx.deliveryStatusUpdates.contains { update in
            if case .failed = update.status { return update.messageID == obsolete.messageID }
            return false
        })

        carolCoord.handleGroupKeyUpdatePayload(from: alice.peerID, payload: payloadA)
        carolCoord.handleGroupKeyUpdatePayload(from: bob.peerID, payload: payloadB)

        daveCoord.handleGroupKeyUpdatePayload(from: bob.peerID, payload: payloadB)
        daveCoord.handleGroupKeyUpdatePayload(from: alice.peerID, payload: payloadA)

        // All four nodes MUST converge to the exact same winning key and group state
        #expect(aliceCtx.groupStore.key(forGroupID: groupID) == winningKey)
        #expect(bobCtx.groupStore.key(forGroupID: groupID) == winningKey)
        #expect(carolCtx.groupStore.key(forGroupID: groupID) == winningKey)
        #expect(daveCtx.groupStore.key(forGroupID: groupID) == winningKey)
        #expect(aliceCtx.groupStore.group(withID: groupID)?.name == "trail-crew-a")
        #expect(bobCtx.groupStore.group(withID: groupID)?.name == "trail-crew-a")
        #expect(carolCtx.groupStore.group(withID: groupID)?.name == "trail-crew-a")
        #expect(daveCtx.groupStore.group(withID: groupID)?.name == "trail-crew-a")
    }

    @Test
    func promoteAndDemoteCoAdminEnforcePrivilegesProtectFounderAndRotateEpoch() throws {
        let alice = TestIdentity(seed: 0x31, nickname: "alice")
        let bob = TestIdentity(seed: 0x32, nickname: "bob")
        let outsider = TestIdentity(seed: 0x33, nickname: "outsider")

        let ctx = MockChatGroupContext(identity: alice)
        let coord = ChatGroupCoordinator(context: ctx)

        let group = try #require(ctx.groupStore.createGroup(named: "admins", creator: alice.member))
        #expect(ctx.groupStore.updateRoster(groupID: group.groupID, members: [alice.member, bob.member]) != nil)
        let keyBeforePromote = try #require(ctx.groupStore.key(forGroupID: group.groupID))

        // Cannot promote non-member or already-admin creator.
        #expect(!coord.promoteCoAdmin(fingerprint: outsider.fingerprint, in: group.peerID))
        #expect(!coord.promoteCoAdmin(fingerprint: alice.fingerprint, in: group.peerID))

        // Promoting bob bumps epoch, rotates key, distributes state, and adds bob to admins.
        #expect(coord.promoteCoAdmin(fingerprint: bob.fingerprint, in: group.peerID))
        let afterPromote = try #require(ctx.groupStore.group(withID: group.groupID))
        #expect(afterPromote.epoch == 2)
        #expect(afterPromote.isAdmin(fingerprint: bob.fingerprint))
        let keyAfterPromote = try #require(ctx.groupStore.key(forGroupID: group.groupID))
        #expect(keyAfterPromote != keyBeforePromote)

        // Founder can never be demoted.
        #expect(!coord.demoteCoAdmin(fingerprint: alice.fingerprint, in: group.peerID))
        // Non-admin cannot be demoted.
        #expect(!coord.demoteCoAdmin(fingerprint: outsider.fingerprint, in: group.peerID))

        // Demoting bob rotates epoch again and strips admin privilege.
        #expect(coord.demoteCoAdmin(fingerprint: bob.fingerprint, in: group.peerID))
        let afterDemote = try #require(ctx.groupStore.group(withID: group.groupID))
        #expect(afterDemote.epoch == 3)
        #expect(!afterDemote.isAdmin(fingerprint: bob.fingerprint))
        #expect(ctx.groupStore.key(forGroupID: group.groupID) != keyAfterPromote)
    }

    @Test
    func slashCommandGroupInviteRemoveListLeaveAndUnknownSend() throws {
        let alice = TestIdentity(seed: 0x41, nickname: "alice")
        let bob = TestIdentity(seed: 0x42, nickname: "bob")

        let ctx = MockChatGroupContext(identity: alice)
        let coord = ChatGroupCoordinator(context: ctx)

        // Empty list & commands outside a group return clear messages.
        if case .success(let emptyList) = coord.listGroups() {
            #expect(emptyList != nil)
        } else {
            Issue.record("Expected empty group list to succeed")
        }
        if case .error = coord.inviteMember(nickname: "") {} else { Issue.record("Expected usage error") }
        if case .error = coord.inviteMember(nickname: "bob") {} else { Issue.record("Expected not-in-group error") }
        if case .error = coord.removeMember(nickname: "") {} else { Issue.record("Expected usage error") }
        if case .error = coord.removeMember(nickname: "bob") {} else { Issue.record("Expected not-in-group error") }
        if case .error = coord.leaveGroup() {} else { Issue.record("Expected not-in-group error") }

        // Create group, verify listGroups formats creator role & count.
        let group = try #require(ctx.groupStore.createGroup(named: "camp", creator: alice.member))
        ctx.selectedPrivateChatPeer = group.peerID
        if case .success(let listMsg) = coord.listGroups() {
            #expect(listMsg?.contains("#camp") == true)
            #expect(listMsg?.contains("(creator)") == true)
        } else {
            Issue.record("Expected populated group list to succeed")
        }

        // Unknown nickname invite fails cleanly.
        if case .error = coord.inviteMember(nickname: "@nobody") {} else { Issue.record("Expected peer-not-found error") }

        // Resolve bob by nickname + identity, invite via slash command, then remove via slash command.
        ctx.peerIDsByNickname["bob"] = bob.peerID
        ctx.peerNicknamesByPeerID[bob.peerID] = "bob"
        ctx.connectedPeers.insert(bob.peerID)
        ctx.fingerprintsByPeerID[bob.peerID] = bob.fingerprint
        ctx.cryptoIdentitiesByPeerID[bob.peerID] = (bob.fingerprint, bob.member.signingKey)

        if case .success = coord.inviteMember(nickname: "@bob") {
            #expect(ctx.groupStore.group(withID: group.groupID)?.members.count == 2)
            #expect(ctx.groupStore.group(withID: group.groupID)?.epoch == 2)
        } else {
            Issue.record("Expected inviteMember(nickname:) to succeed")
        }

        if case .error = coord.removeMember(nickname: "ghost") {} else { Issue.record("Expected member-not-found error") }
        if case .success = coord.removeMember(nickname: "@bob") {
            #expect(ctx.groupStore.group(withID: group.groupID)?.members.count == 1)
            #expect(ctx.groupStore.group(withID: group.groupID)?.epoch == 3)
        } else {
            Issue.record("Expected removeMember(nickname:) to succeed")
        }

        // Leave group via slash command removes group and closes chat.
        if case .success = coord.leaveGroup() {
            #expect(ctx.groupStore.groups.isEmpty)
            #expect(ctx.cancelledOutgoingMediaPeers == [group.peerID])
        } else {
            Issue.record("Expected leaveGroup() to succeed")
        }

        // Sending into an unknown group posts a local private system message without crashing.
        let unknownGroupPeer = PeerID(groupID: Data(repeating: 0xEE, count: 16))
        let messagesBefore = ctx.appendedMessages.count
        coord.sendGroupMessage("hello?", to: unknownGroupPeer)
        #expect(ctx.appendedMessages.count >= messagesBefore)
    }

    @Test
    func leaveGroup_syncsCrewCoordinateCaptureAcrossMultiAndLastGroupTeardown() throws {
        let suiteName = "ChatGroupCoordinatorLeaveCapture-\(UUID().uuidString)"
        let storage = try #require(UserDefaults(suiteName: suiteName))
        storage.removePersistentDomain(forName: suiteName)
        defer { storage.removePersistentDomain(forName: suiteName) }

        let locationManager = LocationStateManager(storage: storage)
        let radarStore = CrewRadarStore(onCoordinateCaptureChanged: { enabled in
            locationManager.setCrewCoordinateCaptureEnabled(enabled)
        })
        let ctx = MockChatGroupContext(identity: me)
        let coord = ChatGroupCoordinator(context: ctx, crewRadarStore: radarStore)

        let groupA = try #require(ctx.groupStore.createGroup(named: "alpha", creator: me.member))
        let groupB = try #require(ctx.groupStore.createGroup(named: "beta", creator: me.member))
        radarStore.setLocationSharing(true, for: groupA.groupID)
        radarStore.setLocationSharing(true, for: groupB.groupID)
        #expect(locationManager.isCrewCoordinateCaptureEnabled)

        if case .success = coord.leaveGroup(peerID: groupA.peerID) {
            #expect(radarStore.sharingGroupIDs == [groupB.groupID])
            #expect(locationManager.isCrewCoordinateCaptureEnabled)
        } else {
            Issue.record("Expected leaveGroup(peerID:) for groupA to succeed")
        }

        ctx.selectedPrivateChatPeer = groupB.peerID
        if case .success = coord.leaveGroup() {
            #expect(radarStore.sharingGroupIDs.isEmpty)
            #expect(!locationManager.isCrewCoordinateCaptureEnabled)
        } else {
            Issue.record("Expected leaveGroup() for last sharing groupB to succeed")
        }
    }

    @Test
    func creatorRemoval_disablesCrewCoordinateCaptureWhenLastSharingGroupRemoved() throws {
        let suiteName = "ChatGroupCoordinatorRemovalCapture-\(UUID().uuidString)"
        let storage = try #require(UserDefaults(suiteName: suiteName))
        storage.removePersistentDomain(forName: suiteName)
        defer { storage.removePersistentDomain(forName: suiteName) }

        let locationManager = LocationStateManager(storage: storage)
        let radarStore = CrewRadarStore(onCoordinateCaptureChanged: { enabled in
            locationManager.setCrewCoordinateCaptureEnabled(enabled)
        })
        let ctx = MockChatGroupContext(identity: me)
        let coord = ChatGroupCoordinator(context: ctx, crewRadarStore: radarStore)
        ctx.fingerprintsByPeerID[creator.peerID] = creator.fingerprint

        let invite = try creatorState(
            epoch: joinedEpoch,
            members: [creator.member, member.member, me.member],
            key: groupKey
        )
        coord.handleGroupInvitePayload(from: creator.peerID, payload: invite)
        #expect(ctx.groupStore.group(withID: groupID) != nil)

        radarStore.setLocationSharing(true, for: groupID)
        #expect(locationManager.isCrewCoordinateCaptureEnabled)

        let removal = try creatorState(
            epoch: joinedEpoch + 1,
            members: [creator.member, member.member],
            key: Data(count: BitchatGroup.keyLength)
        )
        coord.handleGroupKeyUpdatePayload(from: creator.peerID, payload: removal)

        #expect(ctx.groupStore.group(withID: groupID) == nil)
        #expect(radarStore.sharingGroupIDs.isEmpty)
        #expect(!locationManager.isCrewCoordinateCaptureEnabled)
    }

    // MARK: Blocking creators frees unsolicited group slots (#1954)

    @Test
    func blockingSpammerFreesPerCreatorTotalUnsolicitedAndMaxGroupQuotas() throws {
        let ctx = MockChatGroupContext(identity: me)
        let coord = ChatGroupCoordinator(context: ctx)

        // Seed 56 locally participated groups so the store sits at 56/64.
        for idx in 0..<(BitchatGroup.maxGroups - BitchatGroup.maxTotalUnsolicitedGroups) {
            var gid = Data(repeating: 0x00, count: BitchatGroup.groupIDLength)
            gid[0] = 0x50
            gid[1] = UInt8(idx)
            let ownGroup = BitchatGroup(
                groupID: gid,
                name: "my-crew-\(idx)",
                epoch: 1,
                members: [me.member],
                creatorFingerprint: me.fingerprint
            )
            #expect(ctx.groupStore.upsert(ownGroup, key: groupKey))
            ctx.groupStore.markLocallyParticipated(groupID: gid)
        }
        #expect(ctx.groupStore.groups.count == 56)

        // Four spammers each send 3 unsolicited invites: 2 accepted per spammer,
        // filling all 8 unsolicited slots AND hitting the 64-group store cap.
        let spammers = (0..<4).map { TestIdentity(seed: UInt8(0x80 + $0), nickname: "spammer\($0)") }
        var spamGroupIDsByCreator: [String: [Data]] = [:]
        for (sIdx, spammer) in spammers.enumerated() {
            ctx.fingerprintsByPeerID[spammer.peerID] = spammer.fingerprint
            for gIdx in 0..<3 {
                var gid = Data(repeating: 0x00, count: BitchatGroup.groupIDLength)
                gid[0] = 0x90
                gid[1] = UInt8(sIdx * 10 + gIdx)
                let group = BitchatGroup(
                    groupID: gid,
                    name: "spam-\(sIdx)-\(gIdx)",
                    epoch: 1,
                    members: [spammer.member, me.member],
                    creatorFingerprint: spammer.fingerprint
                )
                let encoded = try #require(GroupStatePayload.makeSigned(group: group, key: groupKey, sign: spammer.sign)?.encode())
                coord.handleGroupInvitePayload(from: spammer.peerID, payload: encoded)
                if gIdx < BitchatGroup.maxUnsolicitedGroupsPerCreator {
                    spamGroupIDsByCreator[spammer.fingerprint, default: []].append(gid)
                }
            }
        }
        #expect(ctx.groupStore.groups.count == BitchatGroup.maxGroups)

        // While all 8 unsolicited slots and all 64 store slots are full,
        // a legitimate friend's invite is dropped.
        let friend = TestIdentity(seed: 0xF1, nickname: "friend")
        ctx.fingerprintsByPeerID[friend.peerID] = friend.fingerprint
        let friendGroupID = Data(repeating: 0xF2, count: BitchatGroup.groupIDLength)
        let friendGroup = BitchatGroup(
            groupID: friendGroupID,
            name: "real-friends",
            epoch: 1,
            members: [friend.member, me.member],
            creatorFingerprint: friend.fingerprint
        )
        let friendInvite = try #require(GroupStatePayload.makeSigned(group: friendGroup, key: groupKey, sign: friend.sign)?.encode())
        coord.handleGroupInvitePayload(from: friend.peerID, payload: friendInvite)
        #expect(ctx.groupStore.group(withID: friendGroupID) == nil)

        // Open one spam group chat to verify teardown closes an open spam thread
        // and clears private chat + media state without sending any network packet.
        let firstSpammer = spammers[0]
        let firstSpamIDs = try #require(spamGroupIDsByCreator[firstSpammer.fingerprint])
        let openSpamPeerID = PeerID(groupID: firstSpamIDs[0])
        ctx.selectedPrivateChatPeer = openSpamPeerID
        ctx.clearRecordedEffects()

        ctx.blockedFingerprints.insert(firstSpammer.fingerprint)
        let removed = coord.leaveUnsolicitedGroupsFromBlockedPeers()
        #expect(Set(removed.map(\.groupID)) == Set(firstSpamIDs))
        #expect(ctx.groupStore.groups.count == BitchatGroup.maxGroups - 2)
        #expect(ctx.endPrivateChatCount == 1)
        #expect(Set(ctx.removedPrivateChats) == Set(firstSpamIDs.map(PeerID.init(groupID:))))
        #expect(Set(ctx.cancelledOutgoingMediaPeers) == Set(firstSpamIDs.map(PeerID.init(groupID:))))
        #expect(ctx.meshKeyUpdates.isEmpty)
        #expect(ctx.confirmedNostrSends.isEmpty)
        #expect(ctx.systemMessages.isEmpty)

        // Tombstones block delayed epoch-1 replays even if the spammer is later unblocked.
        for gid in firstSpamIDs {
            #expect(ctx.groupStore.isRemoved(groupID: gid, throughEpoch: 1))
        }

        // Now the friend's invite succeeds because both unsolicited and total slots were freed.
        coord.handleGroupInvitePayload(from: friend.peerID, payload: friendInvite)
        #expect(ctx.groupStore.group(withID: friendGroupID)?.name == "real-friends")
    }

    @Test
    func blockingCoAdminInviterFreesUnsolicitedGroupsCreatedUnderOtherFounders() throws {
        let ctx = MockChatGroupContext(identity: me)
        let coord = ChatGroupCoordinator(context: ctx)
        let coAdminSpammer = TestIdentity(seed: 0xC9, nickname: "coadmin")
        ctx.fingerprintsByPeerID[coAdminSpammer.peerID] = coAdminSpammer.fingerprint

        for idx in 0..<3 {
            let fakeFounder = TestIdentity(seed: UInt8(0xD0 + idx), nickname: "founder\(idx)")
            let gid = Data(repeating: UInt8(0xE0 + idx), count: BitchatGroup.groupIDLength)
            let group = BitchatGroup(
                groupID: gid,
                name: "coadmin-spam-\(idx)",
                epoch: 1,
                members: [fakeFounder.member, coAdminSpammer.member, me.member],
                creatorFingerprint: fakeFounder.fingerprint,
                adminFingerprints: [fakeFounder.fingerprint, coAdminSpammer.fingerprint]
            )
            let encoded = try #require(GroupStatePayload.makeSigned(
                group: group,
                key: groupKey,
                signerFingerprint: coAdminSpammer.fingerprint,
                sign: coAdminSpammer.sign
            )?.encode())
            coord.handleGroupInvitePayload(from: coAdminSpammer.peerID, payload: encoded)
        }

        // Quota caps the co-admin inviter at 2 unsolicited groups despite distinct founders.
        #expect(ctx.groupStore.groups.count == BitchatGroup.maxUnsolicitedGroupsPerCreator)

        // Blocking the co-admin inviter leaves both unsolicited groups cleanly.
        ctx.blockedFingerprints.insert(coAdminSpammer.fingerprint)
        let removed = coord.leaveUnsolicitedGroupsFromBlockedPeers()
        #expect(removed.count == BitchatGroup.maxUnsolicitedGroupsPerCreator)
        #expect(ctx.groupStore.groups.isEmpty)
    }

    @Test
    func blockingCreatorPreservesParticipatedGroupAndDropsBlockedCreatorTraffic() throws {
        let coAdmin = TestIdentity(seed: 0xB5, nickname: "coadmin")
        let ctx = MockChatGroupContext(identity: me)
        let coord = ChatGroupCoordinator(context: ctx)
        ctx.fingerprintsByPeerID[creator.peerID] = creator.fingerprint
        ctx.fingerprintsByPeerID[coAdmin.peerID] = coAdmin.fingerprint

        // Creator invites us to two groups: one we participate in, one we never touch.
        let activeGroup = BitchatGroup(
            groupID: groupID,
            name: "active-crew",
            epoch: 1,
            members: [creator.member, coAdmin.member, member.member, me.member],
            creatorFingerprint: creator.fingerprint,
            adminFingerprints: [creator.fingerprint, coAdmin.fingerprint]
        )
        let activeInvite = try #require(GroupStatePayload.makeSigned(group: activeGroup, key: groupKey, sign: creator.sign)?.encode())
        coord.handleGroupInvitePayload(from: creator.peerID, payload: activeInvite)

        let unsolicitedID = Data(repeating: 0x7B, count: BitchatGroup.groupIDLength)
        let unsolicitedGroup = BitchatGroup(
            groupID: unsolicitedID,
            name: "unsolicited-spam",
            epoch: 1,
            members: [creator.member, me.member],
            creatorFingerprint: creator.fingerprint
        )
        let unsolicitedInvite = try #require(GroupStatePayload.makeSigned(group: unsolicitedGroup, key: groupKey, sign: creator.sign)?.encode())
        coord.handleGroupInvitePayload(from: creator.peerID, payload: unsolicitedInvite)

        // Participate in `active-crew` by sending a message.
        coord.sendGroupMessage("count me in", to: activeGroup.peerID)
        #expect(ctx.groupStore.isLocallyParticipated(groupID: activeGroup.groupID))
        #expect(!ctx.groupStore.isLocallyParticipated(groupID: unsolicitedID))

        // Block creator: unsolicited group is removed, participated group stays intact!
        ctx.blockedFingerprints.insert(creator.fingerprint)
        let removed = coord.leaveUnsolicitedGroupsFromBlockedPeers()
        #expect(removed.map(\.groupID) == [unsolicitedID])
        #expect(ctx.groupStore.group(withID: unsolicitedID) == nil)
        #expect(ctx.groupStore.group(withID: activeGroup.groupID) != nil)

        // Inside the kept active group, messages and state updates from the blocked creator
        // are dropped, while unblocked members and co-admins continue normally.
        let blockedMsg = try GroupCrypto.sealMessage(
            content: "from blocked creator",
            messageID: "blocked-creator-msg",
            senderNickname: creator.nickname,
            senderSigningKey: creator.member.signingKey,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
            groupID: activeGroup.groupID,
            epoch: 1,
            key: groupKey,
            sign: creator.sign
        )
        coord.handleGroupMessagePayload(blockedMsg, timestamp: Date())
        #expect(!ctx.privateMessages(for: activeGroup.peerID).contains { $0.id == "blocked-creator-msg" })

        let allowedMsg = try GroupCrypto.sealMessage(
            content: "from unblocked member",
            messageID: "allowed-member-msg",
            senderNickname: member.nickname,
            senderSigningKey: member.member.signingKey,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
            groupID: activeGroup.groupID,
            epoch: 1,
            key: groupKey,
            sign: member.sign
        )
        coord.handleGroupMessagePayload(allowedMsg, timestamp: Date())
        #expect(ctx.privateMessages(for: activeGroup.peerID).contains { $0.id == "allowed-member-msg" })

        // Blocked creator's eviction attempt is dropped; co-admin rotation still applies.
        let blockedEviction = try #require(GroupStatePayload.makeSigned(
            group: BitchatGroup(
                groupID: activeGroup.groupID,
                name: "active-crew",
                epoch: 2,
                members: [creator.member, coAdmin.member, member.member],
                creatorFingerprint: creator.fingerprint,
                adminFingerprints: [creator.fingerprint, coAdmin.fingerprint]
            ),
            key: Data(count: BitchatGroup.keyLength),
            sign: creator.sign
        )?.encode())
        coord.handleGroupKeyUpdatePayload(from: creator.peerID, payload: blockedEviction)
        #expect(ctx.groupStore.group(withID: activeGroup.groupID)?.epoch == 1)

        let rotatedKey = Data(repeating: 0x6D, count: BitchatGroup.keyLength)
        let coAdminRotation = try #require(GroupStatePayload.makeSigned(
            group: BitchatGroup(
                groupID: activeGroup.groupID,
                name: "active-crew",
                epoch: 2,
                members: [creator.member, coAdmin.member, member.member, me.member],
                creatorFingerprint: creator.fingerprint,
                adminFingerprints: [creator.fingerprint, coAdmin.fingerprint]
            ),
            key: rotatedKey,
            signerFingerprint: coAdmin.fingerprint,
            sign: coAdmin.sign
        )?.encode())
        coord.handleGroupKeyUpdatePayload(from: coAdmin.peerID, payload: coAdminRotation)
        #expect(ctx.groupStore.group(withID: activeGroup.groupID)?.epoch == 2)
        #expect(ctx.groupStore.key(forGroupID: activeGroup.groupID) == rotatedKey)
    }

    @Test
    func coAdminInviteSpoofingLocalUserAsCreatorIsRemovedAndFreesQuotaOnBlock() throws {
        let ctx = MockChatGroupContext(identity: me)
        let coord = ChatGroupCoordinator(context: ctx)
        let coAdminSpammer = TestIdentity(seed: 0xCA, nickname: "spoofadmin")
        ctx.fingerprintsByPeerID[coAdminSpammer.peerID] = coAdminSpammer.fingerprint

        // Spammer lists `me` as `creatorFingerprint` and themselves as co-admin signer.
        for idx in 0..<3 {
            let gid = Data(repeating: UInt8(0xB0 + idx), count: BitchatGroup.groupIDLength)
            let spoofed = BitchatGroup(
                groupID: gid,
                name: "spoof-me-\(idx)",
                epoch: 1,
                members: [me.member, coAdminSpammer.member],
                creatorFingerprint: me.fingerprint,
                adminFingerprints: [me.fingerprint, coAdminSpammer.fingerprint]
            )
            let encoded = try #require(GroupStatePayload.makeSigned(
                group: spoofed,
                key: groupKey,
                signerFingerprint: coAdminSpammer.fingerprint,
                sign: coAdminSpammer.sign
            )?.encode())
            coord.handleGroupInvitePayload(from: coAdminSpammer.peerID, payload: encoded)
        }

        // Still capped at 2 unsolicited groups, with the real inviter pinned.
        #expect(ctx.groupStore.groups.count == BitchatGroup.maxUnsolicitedGroupsPerCreator)
        for group in ctx.groupStore.groups {
            #expect(group.creatorFingerprint == me.fingerprint)
            #expect(!ctx.groupStore.isLocallyParticipated(groupID: group.groupID))
            #expect(ctx.groupStore.unsolicitedInviterFingerprint(forGroupID: group.groupID) == coAdminSpammer.fingerprint)
        }

        // Blocking the co-admin inviter must remove the spoofed groups and free their slots.
        ctx.blockedFingerprints.insert(coAdminSpammer.fingerprint)
        let removed = coord.leaveUnsolicitedGroupsFromBlockedPeers()
        #expect(removed.count == BitchatGroup.maxUnsolicitedGroupsPerCreator)
        #expect(ctx.groupStore.groups.isEmpty)
    }

    @Test
    func unflaggedGroupWithPriorLocalMessagePromotesToParticipatedAndSurvivesFounderBlock() throws {
        let ctx = MockChatGroupContext(identity: me)
        let coord = ChatGroupCoordinator(context: ctx)

        // Simulate a pre-upgrade group missing `locallyParticipatedGroupIDs`
        // where chat history already holds an outgoing message from `me`.
        let legacyActive = BitchatGroup(
            groupID: groupID,
            name: "upgraded-crew",
            epoch: 2,
            members: [creator.member, me.member],
            creatorFingerprint: creator.fingerprint
        )
        #expect(ctx.groupStore.upsert(legacyActive, key: groupKey))
        #expect(!ctx.groupStore.isLocallyParticipated(groupID: groupID))

        let priorOutgoing = BitchatMessage(
            id: "legacy-local-1",
            sender: ctx.nickname,
            content: "[voice] voice_0102030405060708.m4a",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: legacyActive.name,
            senderPeerID: ctx.myPeerID,
            deliveryStatus: .sent
        )
        #expect(ctx.appendPrivateMessage(priorOutgoing, to: legacyActive.peerID))

        ctx.blockedFingerprints.insert(creator.fingerprint)
        let removed = coord.leaveUnsolicitedGroupsFromBlockedPeers()
        #expect(removed.isEmpty)
        #expect(ctx.groupStore.isLocallyParticipated(groupID: groupID))
        #expect(ctx.groupStore.group(withID: groupID) == legacyActive)
        #expect(ctx.groupStore.key(forGroupID: groupID) == groupKey)
    }

    @Test
    func spoofedRosterSelfImpersonationAndPrefixCollisionDoNotInferParticipation() throws {
        let ctx = MockChatGroupContext(identity: me)
        let coord = ChatGroupCoordinator(context: ctx)
        ctx.fingerprintsByPeerID[creator.peerID] = creator.fingerprint

        // Second attacker key whose roster fingerprint shares our 16-hex short peer ID.
        let prefixColliderKey = Curve25519.Signing.PrivateKey()
        let collidingFingerprint = String(me.fingerprint.prefix(16)) + String(repeating: "f", count: 48)
        let prefixCollideMember = GroupMember(
            fingerprint: collidingFingerprint,
            signingKey: prefixColliderKey.publicKey.rawRepresentation,
            nickname: me.nickname
        )

        let forgedGroup = BitchatGroup(
            groupID: groupID,
            name: "forged-roster",
            epoch: 1,
            members: [
                creator.member,
                me.impersonated(by: attacker),
                prefixCollideMember
            ],
            creatorFingerprint: creator.fingerprint
        )
        let invite = try #require(GroupStatePayload.makeSigned(group: forgedGroup, key: groupKey, sign: creator.sign)?.encode())
        coord.handleGroupInvitePayload(from: creator.peerID, payload: invite)
        #expect(ctx.groupStore.group(withID: groupID) != nil)
        #expect(!ctx.groupStore.isLocallyParticipated(groupID: groupID))

        // 1. Exact self-fingerprint impersonation under a foreign signing key is dropped on ingest.
        let exactFingerprintForgery = try GroupCrypto.sealMessage(
            content: "spoofed exact fingerprint",
            messageID: "forged-exact-1",
            senderNickname: me.nickname,
            senderSigningKey: attacker.member.signingKey,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
            groupID: groupID,
            epoch: 1,
            key: groupKey,
            sign: attacker.sign
        )
        coord.handleGroupMessagePayload(exactFingerprintForgery, timestamp: Date())
        #expect(ctx.privateMessages(for: forgedGroup.peerID).isEmpty)

        // 2. Prefix-colliding roster entry produces `senderPeerID == me.peerID` on an inbound
        //    message, yet lacks local send provenance so it must never promote participation.
        let prefixCollisionForgery = try GroupCrypto.sealMessage(
            content: "spoofed short peer ID",
            messageID: "forged-prefix-1",
            senderNickname: me.nickname,
            senderSigningKey: prefixColliderKey.publicKey.rawRepresentation,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
            groupID: groupID,
            epoch: 1,
            key: groupKey,
            sign: { try? prefixColliderKey.signature(for: $0) }
        )
        coord.handleGroupMessagePayload(prefixCollisionForgery, timestamp: Date())
        let storedInbound = try #require(ctx.privateMessages(for: forgedGroup.peerID).first)
        #expect(storedInbound.senderPeerID == ctx.myPeerID)
        #expect(storedInbound.deliveryStatus == .sending)

        ctx.blockedFingerprints.insert(creator.fingerprint)
        let removed = coord.leaveUnsolicitedGroupsFromBlockedPeers()
        #expect(removed.map(\.groupID) == [groupID])
        #expect(!ctx.groupStore.isLocallyParticipated(groupID: groupID))
        #expect(ctx.groupStore.groups.isEmpty)
    }

    @Test
    func deferredPrivateHistoryRestorePreservesLegacyParticipatedGroupAndPrunesUnsolicited() throws {
        let ctx = MockChatGroupContext(identity: me)
        ctx.isPrivateHistoryReadyForGroupPruning = false
        let coord = ChatGroupCoordinator(context: ctx)
        ctx.fingerprintsByPeerID[creator.peerID] = creator.fingerprint

        let legacyVoiceID = Data(repeating: 0x61, count: BitchatGroup.groupIDLength)
        let legacyVoiceKey = Data(repeating: 0x62, count: BitchatGroup.keyLength)
        let legacyVoiceGroup = BitchatGroup(
            groupID: legacyVoiceID,
            name: "legacy-ptt",
            epoch: 1,
            members: [creator.member, me.member],
            creatorFingerprint: creator.fingerprint
        )
        #expect(ctx.groupStore.upsert(legacyVoiceGroup, key: legacyVoiceKey))

        let spamID = Data(repeating: 0x63, count: BitchatGroup.groupIDLength)
        let spamKey = Data(repeating: 0x64, count: BitchatGroup.keyLength)
        let spamGroup = BitchatGroup(
            groupID: spamID,
            name: "unsolicited-spam",
            epoch: 1,
            members: [creator.member, me.member],
            creatorFingerprint: creator.fingerprint
        )
        let spamInvite = try #require(GroupStatePayload.makeSigned(group: spamGroup, key: spamKey, sign: creator.sign)?.encode())
        coord.handleGroupInvitePayload(from: creator.peerID, payload: spamInvite)

        // Blocking while private history is still restoring must defer destructive pruning.
        ctx.blockedFingerprints.insert(creator.fingerprint)
        #expect(coord.leaveUnsolicitedGroupsFromBlockedPeers().isEmpty)
        #expect(ctx.groupStore.group(withID: legacyVoiceID) != nil)
        #expect(ctx.groupStore.key(forGroupID: legacyVoiceID) == legacyVoiceKey)
        #expect(ctx.groupStore.group(withID: spamID) != nil)

        // History restore finishes and merges a pre-upgrade outgoing BLE PTT voice message.
        let restoredVoice = BitchatMessage(
            id: "restored-ptt-1",
            sender: ctx.nickname,
            content: "[voice] voice_fedcba9876543210.m4a",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: legacyVoiceGroup.name,
            senderPeerID: ctx.myPeerID,
            deliveryStatus: .sent
        )
        #expect(ctx.appendPrivateMessage(restoredVoice, to: legacyVoiceGroup.peerID))
        ctx.isPrivateHistoryReadyForGroupPruning = true

        let removed = coord.leaveUnsolicitedGroupsFromBlockedPeers()
        #expect(removed.map(\.groupID) == [spamID])
        #expect(ctx.groupStore.isLocallyParticipated(groupID: legacyVoiceID))
        #expect(ctx.groupStore.group(withID: legacyVoiceID) == legacyVoiceGroup)
        #expect(ctx.groupStore.key(forGroupID: legacyVoiceID) == legacyVoiceKey)
        #expect(ctx.groupStore.group(withID: spamID) == nil)
        #expect(ctx.groupStore.key(forGroupID: spamID) == nil)
    }

    @Test
    func lockedGroupStorePruneDoesNotTriggerAsyncDiskReadsAndPendingLoadCoalesces() async throws {
        let keychain = MockKeychain()
        let suiteName = "locked-prune-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(suiteName, isDirectory: true)
            .appendingPathComponent("groups.json")
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        // Write a persisted group on disk, then simulate a locked-Keychain launch.
        let writer = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: NotificationCenter())
        let spamGroup = BitchatGroup(
            groupID: groupID,
            name: "locked-spam",
            epoch: 1,
            members: [creator.member, me.member],
            creatorFingerprint: creator.fingerprint
        )
        #expect(writer.upsert(spamGroup, key: groupKey, isUnsolicitedInvite: true))
        AppSupportFileStore.drainPendingWrites()

        var asyncReadCount = 0
        keychain.simulatedReadError = .deviceLocked
        keychain.simulatedReadErrorKeys = ["groupStoreEncryptionKey"]
        let lockedStore = GroupStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: NotificationCenter(),
            loadSynchronously: true,
            readRosterAsync: { completion in
                asyncReadCount += 1
                completion(.success(nil))
            }
        )
        #expect(lockedStore.isInitialLoadSettled)
        #expect(!lockedStore.hasCompleteRosterState)

        let lockedCtx = MockChatGroupContext(identity: me, groupStore: lockedStore)
        lockedCtx.blockedFingerprints.insert(creator.fingerprint)
        let lockedCoord = ChatGroupCoordinator(context: lockedCtx)
        for _ in 0..<5 {
            #expect(lockedCoord.leaveUnsolicitedGroupsFromBlockedPeers().isEmpty)
        }
        // Must NEVER spawn background roster reads while Keychain is locked.
        #expect(asyncReadCount == 0)

        // While initial async load IS pending, repeated prune requests coalesce
        // onto the single in-flight read and prune once it settles.
        keychain.simulatedReadError = nil
        keychain.simulatedReadErrorKeys = nil
        var pendingCompletion: GroupStore.RosterReadCompletion?
        var pendingReadCalls = 0
        let pendingStore = GroupStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: NotificationCenter(),
            loadSynchronously: false,
            readRosterAsync: { completion in
                pendingReadCalls += 1
                pendingCompletion = completion
            }
        )
        #expect(!pendingStore.isInitialLoadSettled)
        #expect(pendingReadCalls == 1)

        let pendingCtx = MockChatGroupContext(identity: me, groupStore: pendingStore)
        pendingCtx.blockedFingerprints.insert(creator.fingerprint)
        let pendingCoord = ChatGroupCoordinator(context: pendingCtx)
        for _ in 0..<5 {
            #expect(pendingCoord.leaveUnsolicitedGroupsFromBlockedPeers().isEmpty)
        }
        #expect(pendingReadCalls == 1)

        let rawOnDisk = try Data(contentsOf: fileURL)
        pendingCompletion?(.success(rawOnDisk))
        let prunedAfterSettle = await TestHelpers.waitUntil {
            pendingStore.isInitialLoadSettled && pendingStore.groups.isEmpty
        }
        #expect(prunedAfterSettle)
        #expect(pendingReadCalls == 1)
    }
}
