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
    let groupStore = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
    var groupOutboxStore: GroupOutboxStore?

    private let identity: TestIdentity

    init(identity: TestIdentity) {
        self.identity = identity
        self.myPeerID = identity.peerID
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
    func coAdminInvitesNamingAnotherCreatorCountForTheSenderNotThatCreator() throws {
        let context = MockChatGroupContext(identity: me)
        let coordinator = ChatGroupCoordinator(context: context)
        context.fingerprintsByPeerID[creator.peerID] = creator.fingerprint
        context.fingerprintsByPeerID[attacker.peerID] = attacker.fingerprint

        func newGroupID(_ index: Int) -> Data { Data(repeating: UInt8(0x30 + index), count: 16) }
        /// An invite to a new group that names `creator` as its creator. Only
        /// the signer is authenticated: the attacker lists itself as co-admin.
        func invite(_ index: Int, signedBy signer: TestIdentity) throws -> Data {
            let group = BitchatGroup(
                groupID: newGroupID(index),
                name: "group \(index)",
                epoch: 1,
                members: [creator.member, attacker.member, me.member],
                creatorFingerprint: creator.fingerprint,
                adminFingerprints: [creator.fingerprint, attacker.fingerprint]
            )
            let payload = try #require(GroupStatePayload.makeSigned(
                group: group,
                key: groupKey,
                signerFingerprint: signer.fingerprint,
                sign: signer.sign
            ))
            return try #require(payload.encode())
        }

        // The attacker gets its own quota and no more.
        let attackerInvites = BitchatGroup.maxUnsolicitedGroupsPerCreator + 1
        for index in 0..<attackerInvites {
            coordinator.handleGroupInvitePayload(from: attacker.peerID, payload: try invite(index, signedBy: attacker))
        }
        #expect(context.groupStore.groups.count == BitchatGroup.maxUnsolicitedGroupsPerCreator)

        // The named creator did not send those invites, so its own invite is accepted.
        coordinator.handleGroupInvitePayload(from: creator.peerID, payload: try invite(attackerInvites, signedBy: creator))
        #expect(context.groupStore.group(withID: newGroupID(attackerInvites)) != nil)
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
    func groupMessageCannotCarryAReceivedMediaID() throws {
        let (context, coordinator, joined) = try makeJoinedGroup()
        // Each device derives this ID itself from a file it received.
        let receivedMediaID = "media-\(String(repeating: "c", count: 32))"
        let ordinaryID = UUID().uuidString

        for messageID in [receivedMediaID, ordinaryID] {
            let payload = try GroupCrypto.sealMessage(
                content: "hi there",
                messageID: messageID,
                senderNickname: member.nickname,
                senderSigningKey: member.member.signingKey,
                timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
                groupID: joined.groupID,
                epoch: joined.epoch,
                key: groupKey,
                sign: member.sign
            )
            // Consumed either way, so a dropped message is not buffered.
            #expect(coordinator.handleGroupMessagePayload(payload, timestamp: Date()))
        }

        // Only the same member's ordinary message is shown.
        #expect(context.appendedMessages.map(\.message.id) == [ordinaryID])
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

    @Test
    func stealthMode_omitsSignedNostrBindingAndGroupRoutingPubkey() throws {
        let ctx = MockChatGroupContext(identity: me)
        ctx.ownNostrIdentity = try NostrIdentity.generate()
        let coord = ChatGroupCoordinator(context: ctx)

        // First send in Everyday Mode to populate the cached SignedNostrBinding, then switch to Stealth Mode.
        ctx.isStealthMode = false
        if case .success = coord.createGroup(named: "everyday-ops") {
            let everyday = try #require(ctx.groupStore.groups.first(where: { $0.name == "everyday-ops" }))
            let everydayKey = try #require(ctx.groupStore.key(forGroupID: everyday.groupID))
            coord.sendGroupMessage("everyday hello", to: everyday.peerID)
            let everydayRaw = try #require(ctx.broadcastedGroupPayloads.last)
            let everydayEnvelope = try #require(GroupMessageEnvelope.decode(everydayRaw))
            let openedEveryday = try GroupCrypto.openMessage(everydayEnvelope, key: everydayKey)
            #expect(openedEveryday.senderNostrPubkeyHex == ctx.ownNostrIdentity?.publicKeyHex.lowercased())

            // Switch to Stealth Mode: cached binding must be cleared and NOT emitted on messages or check-ins.
            ctx.isStealthMode = true
            coord.sendGroupMessage("stealth hello", to: everyday.peerID)
            let msgRaw = try #require(ctx.broadcastedGroupPayloads.last)
            let msgEnvelope = try #require(GroupMessageEnvelope.decode(msgRaw))
            let openedMsg = try GroupCrypto.openMessage(msgEnvelope, key: everydayKey)
            #expect(openedMsg.senderNostrPubkeyHex == nil)

            coord.sendCrewCheckIn(.safe, location: nil, to: everyday.peerID)
            let checkInRaw = try #require(ctx.broadcastedGroupPayloads.last)
            let checkInEnvelope = try #require(GroupMessageEnvelope.decode(checkInRaw))
            let openedCheckIn = try GroupCrypto.openMessage(checkInEnvelope, key: everydayKey)
            #expect(openedCheckIn.senderNostrPubkeyHex == nil)
        } else {
            Issue.record("Expected createGroup in Everyday Mode to succeed")
        }

        // Group created in Stealth Mode omits our permanent Nostr pubkey from creator & invites.
        ctx.isStealthMode = true
        if case .success = coord.createGroup(named: "stealth-ops") {
            let created = try #require(ctx.groupStore.groups.first(where: { $0.name == "stealth-ops" }))
            #expect(created.creator?.nostrPubkeyHex == nil)
        } else {
            Issue.record("Expected createGroup in Stealth Mode to succeed")
        }
    }

    @Test
    func removalNoticeKey_cannotOverwriteRemainingMemberKeyAndNeverUsesUnverifiedNostrRoute() throws {
        let (context, coordinator, _) = try makeJoinedGroup()

        // Remaining member receives an admin-signed removal-notice payload containing themselves
        // with `GroupStatePayload.removalNoticeKey` (0xFF...FF) at epoch+1 -> MUST be dropped!
        let remainingRemovalNotice = try creatorState(
            epoch: joinedEpoch + 1,
            members: [creator.member, me.member],
            key: GroupStatePayload.removalNoticeKey
        )
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: remainingRemovalNotice)
        #expect(context.groupStore.group(withID: groupID)?.epoch == joinedEpoch)
        #expect(context.groupStore.key(forGroupID: groupID) == groupKey)

        // GroupStore.upsert also rejects `removalNoticeKey` directly.
        let dummyGroup = try #require(context.groupStore.group(withID: groupID))
        #expect(!context.groupStore.upsert(dummyGroup, key: GroupStatePayload.removalNoticeKey))

        // Real removed member still tears down cleanly when receiving `removalNoticeKey` without themselves.
        let actualRemoval = try creatorState(
            epoch: joinedEpoch + 1,
            members: [creator.member, member.member],
            key: GroupStatePayload.removalNoticeKey
        )
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: actualRemoval)
        #expect(context.groupStore.group(withID: groupID) == nil)
    }

    @Test
    func coAdminCannotSubstituteAnotherMembersSigningKeyAcrossStateUpdates() throws {
        let coAdmin = TestIdentity(seed: 0xAA, nickname: "co-admin")
        let victimAdmin = TestIdentity(seed: 0xBB, nickname: "victim-admin")
        let attackerSigningKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation

        let ctx = MockChatGroupContext(identity: me)
        let coord = ChatGroupCoordinator(context: ctx)
        ctx.fingerprintsByPeerID[creator.peerID] = creator.fingerprint
        ctx.fingerprintsByPeerID[coAdmin.peerID] = coAdmin.fingerprint

        let initialGroup = BitchatGroup(
            groupID: groupID,
            name: "crew",
            epoch: joinedEpoch,
            members: [creator.member, coAdmin.member, victimAdmin.member, me.member],
            creatorFingerprint: creator.fingerprint,
            adminFingerprints: [creator.fingerprint, coAdmin.fingerprint, victimAdmin.fingerprint]
        )
        let initialPayload = try #require(
            GroupStatePayload.makeSigned(group: initialGroup, key: groupKey, signerFingerprint: creator.fingerprint, sign: creator.sign)?.encode()
        )
        coord.handleGroupInvitePayload(from: creator.peerID, payload: initialPayload)
        #expect(ctx.groupStore.group(withID: groupID)?.members.first(where: { $0.fingerprint == victimAdmin.fingerprint })?.signingKey == victimAdmin.member.signingKey)

        // Rogue co-admin attempts to replace victimAdmin's Ed25519 signing key at epoch+1.
        let hijackedVictim = GroupMember(
            fingerprint: victimAdmin.fingerprint,
            signingKey: attackerSigningKey,
            nickname: victimAdmin.nickname
        )
        let rotatedKey = Data(repeating: 0x77, count: BitchatGroup.keyLength)
        let tamperedGroup = BitchatGroup(
            groupID: groupID,
            name: "crew",
            epoch: joinedEpoch + 1,
            members: [creator.member, coAdmin.member, hijackedVictim, me.member],
            creatorFingerprint: creator.fingerprint,
            adminFingerprints: [creator.fingerprint, coAdmin.fingerprint, victimAdmin.fingerprint]
        )
        let tamperedPayload = try #require(
            GroupStatePayload.makeSigned(group: tamperedGroup, key: rotatedKey, signerFingerprint: coAdmin.fingerprint, sign: coAdmin.sign)?.encode()
        )
        coord.handleGroupKeyUpdatePayload(from: coAdmin.peerID, payload: tamperedPayload)

        // Update MUST be dropped; epoch, key, and victimAdmin's signing key remain unchanged.
        let stored = try #require(ctx.groupStore.group(withID: groupID))
        #expect(stored.epoch == joinedEpoch)
        #expect(ctx.groupStore.key(forGroupID: groupID) == groupKey)
        #expect(stored.members.first(where: { $0.fingerprint == victimAdmin.fingerprint })?.signingKey == victimAdmin.member.signingKey)

        // Direct GroupStore.upsert also refuses mutated member signing keys.
        #expect(!ctx.groupStore.upsert(tamperedGroup, key: rotatedKey))
    }
}

// MARK: - The creator takes the admin role away

/// An admin that the creator removes may not have told everyone its own states
/// yet, or may sign new ones. Members must end on the creator's state.
@MainActor
extension ChatGroupCoordinatorContextTests {
    private var coAdmin: TestIdentity { TestIdentity.coAdmin }
    /// Loses to every other key in the order of concurrent changes.
    private var largestKey: Data { Data(repeating: 0xFE, count: 32) }

    private func state(
        epoch: UInt32,
        key: Data,
        members: [GroupMember],
        admins: [TestIdentity],
        signedBy signer: TestIdentity
    ) throws -> Data {
        let group = BitchatGroup(
            groupID: groupID,
            name: "trail crew",
            epoch: epoch,
            members: members,
            creatorFingerprint: creator.fingerprint,
            adminFingerprints: admins.map(\.fingerprint)
        )
        let payload = GroupStatePayload.makeSigned(
            group: group, key: key, signerFingerprint: signer.fingerprint, sign: signer.sign
        )
        return try #require(payload?.encode())
    }

    /// Everyone but `removed`, with `coAdmin` as the only other admin.
    private func removal(of removed: TestIdentity, epoch: UInt32) throws -> Data {
        let members = [creator, member, coAdmin, me].filter { $0.fingerprint != removed.fingerprint }.map(\.member)
        return try state(epoch: epoch, key: largestKey, members: members, admins: [creator, coAdmin], signedBy: creator)
    }

    private func memberState(epoch: UInt32, key: Data, signedBy signer: TestIdentity? = nil) throws -> Data {
        try state(
            epoch: epoch,
            key: key,
            members: [creator, member, coAdmin, me].map(\.member),
            admins: [creator, member, coAdmin],
            signedBy: signer ?? member
        )
    }

    /// A group that I joined with `member` and `coAdmin` as admins.
    private func makeGroupWithAdmins(
        members: [GroupMember]? = nil,
        alsoAdmin: [TestIdentity] = []
    ) throws -> (MockChatGroupContext, ChatGroupCoordinator) {
        let context = MockChatGroupContext(identity: me)
        let coordinator = ChatGroupCoordinator(context: context)
        for peer in [creator, member, coAdmin, attacker] {
            context.fingerprintsByPeerID[peer.peerID] = peer.fingerprint
        }
        coordinator.handleGroupInvitePayload(from: creator.peerID, payload: try state(
            epoch: joinedEpoch,
            key: groupKey,
            members: members ?? [creator, member, coAdmin, me].map(\.member),
            admins: [creator, member, coAdmin] + alsoAdmin,
            signedBy: creator
        ))
        #expect(context.groupStore.group(withID: groupID)?.epoch == joinedEpoch)
        return (context, coordinator)
    }

    private func expectCreatorsState(_ context: MockChatGroupContext, epoch: UInt32) {
        #expect(context.groupStore.group(withID: groupID)?.epoch == epoch)
        #expect(context.groupStore.key(forGroupID: groupID) == largestKey)
    }

    @Test("The creator's removal of an admin wins over that admin's states, in either order", arguments: [1, 2, BitchatGroup.maxEpochStep], [true, false])
    func removalWinsOverTheRemovedAdmin(ahead: UInt32, removalFirst: Bool) throws {
        let (context, coordinator) = try makeGroupWithAdmins()
        let own = try memberState(epoch: joinedEpoch + ahead, key: Data(count: 32))
        let removal = try removal(of: member, epoch: joinedEpoch + 1)
        if removalFirst {
            coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: removal)
            coordinator.handleGroupKeyUpdatePayload(from: member.peerID, payload: own)
        } else {
            coordinator.handleGroupKeyUpdatePayload(from: member.peerID, payload: own)
            #expect(context.groupStore.group(withID: groupID)?.epoch == joinedEpoch + ahead)
            coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: removal)
        }
        expectCreatorsState(context, epoch: joinedEpoch + 1)
        #expect(context.groupStore.group(withID: groupID)?.isMember(fingerprint: member.fingerprint) == false)
    }

    @Test("It also wins over an admin that the removed one named")
    func removalWinsOverAnAdminNamedByTheRemovedOne() throws {
        let (context, coordinator) = try makeGroupWithAdmins()
        let members = [creator, member, coAdmin, me, attacker].map(\.member)
        for (ahead, signer) in [(UInt32(5), member), (6, attacker)] {
            coordinator.handleGroupKeyUpdatePayload(from: signer.peerID, payload: try state(
                epoch: joinedEpoch + ahead, key: Data(count: 32), members: members,
                admins: [creator, coAdmin, attacker], signedBy: signer
            ))
        }
        #expect(context.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 6)

        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(of: member, epoch: joinedEpoch + 1))
        expectCreatorsState(context, epoch: joinedEpoch + 1)
    }

    @Test("Another admin's copy does not hide who made a state")
    func copyKeepsTheSignerOfTheState() throws {
        let (context, coordinator) = try makeGroupWithAdmins()
        let key = Data(count: 32)
        for signer in [member, coAdmin] {
            coordinator.handleGroupKeyUpdatePayload(
                from: signer.peerID, payload: try memberState(epoch: joinedEpoch + 5, key: key, signedBy: signer)
            )
        }
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(of: member, epoch: joinedEpoch + 1))
        expectCreatorsState(context, epoch: joinedEpoch + 1)
    }

    @Test("A co-admin's newer state stands when the creator keeps that admin")
    func keptAdminsStateStands() throws {
        let (context, coordinator) = try makeGroupWithAdmins()
        let key = Data(repeating: 0x33, count: 32)
        coordinator.handleGroupKeyUpdatePayload(
            from: coAdmin.peerID, payload: try memberState(epoch: joinedEpoch + 5, key: key, signedBy: coAdmin)
        )
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(of: member, epoch: joinedEpoch + 1))
        #expect(context.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 5)
        #expect(context.groupStore.key(forGroupID: groupID) == key)
    }

    @Test("An older state from the creator that arrives late changes nothing")
    func olderCreatorStateChangesNothing() throws {
        let (context, coordinator) = try makeGroupWithAdmins()
        // The creator removes the admin and then takes them back.
        coordinator.handleGroupKeyUpdatePayload(
            from: member.peerID, payload: try memberState(epoch: joinedEpoch + 5, key: groupKey)
        )
        coordinator.handleGroupKeyUpdatePayload(
            from: creator.peerID, payload: try memberState(epoch: joinedEpoch + 2, key: largestKey, signedBy: creator)
        )
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(of: member, epoch: joinedEpoch + 1))
        #expect(context.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 5)
        #expect(context.groupStore.key(forGroupID: groupID) == groupKey)
    }

    @Test("An admin's own device follows the creator who takes the role away")
    func demotedDeviceFollowsTheCreator() throws {
        let (context, coordinator) = try makeGroupWithAdmins(alsoAdmin: [me])
        let peerID = PeerID(groupID: groupID)
        #expect(coordinator.demoteCoAdmin(fingerprint: member.fingerprint, in: peerID))
        #expect(coordinator.promoteCoAdmin(fingerprint: member.fingerprint, in: peerID))
        #expect(context.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 2)

        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try state(
            epoch: joinedEpoch + 1, key: largestKey, members: [creator, member, coAdmin, me].map(\.member),
            admins: [creator, coAdmin], signedBy: creator
        ))
        expectCreatorsState(context, epoch: joinedEpoch + 1)
    }

    @Test("An admin drops the key deliveries it owed for a state that the creator overrules")
    func overruledStateLeavesNoPendingDeliveries() throws {
        let (context, coordinator) = try makeGroupWithAdmins(alsoAdmin: [me])
        context.dmRelayConnected = false
        let peerID = PeerID(groupID: groupID)
        #expect(coordinator.demoteCoAdmin(fingerprint: coAdmin.fingerprint, in: peerID))
        #expect(coordinator.promoteCoAdmin(fingerprint: coAdmin.fingerprint, in: peerID))
        func isOwed() -> Bool {
            context.groupStore.pendingKeyDelivery(groupID: groupID, memberFingerprint: coAdmin.fingerprint) != nil
        }
        coordinator.handleGroupKeyUpdatePayload(from: member.peerID, payload: try state(
            epoch: joinedEpoch + 3, key: groupKey, members: [creator, member, coAdmin, me].map(\.member),
            admins: [creator, member, coAdmin, me], signedBy: member
        ))
        #expect(isOwed())

        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try state(
            epoch: joinedEpoch + 1, key: largestKey, members: [creator, coAdmin, me].map(\.member),
            admins: [creator, coAdmin, me], signedBy: creator
        ))
        expectCreatorsState(context, epoch: joinedEpoch + 1)
        #expect(!isOwed())
    }

    @Test("A member that goes back behind a promotion catches up from the admin who made it")
    func memberBehindAPromotionCatchesUp() throws {
        let (context, coordinator) = try makeGroupWithAdmins()
        // The creator's change arrives after the co-admin promoted someone and
        // that admin changed the group too.
        let members = [creator, member, coAdmin, me, attacker].map(\.member)
        func change(ahead: UInt32, key: Data, promoted: Bool, signedBy signer: TestIdentity) throws {
            coordinator.handleGroupKeyUpdatePayload(from: signer.peerID, payload: try state(
                epoch: joinedEpoch + ahead, key: key, members: members,
                admins: [creator, member, coAdmin] + (promoted ? [attacker] : []), signedBy: signer
            ))
        }
        try change(ahead: 2, key: groupKey, promoted: true, signedBy: coAdmin)
        try change(ahead: 3, key: groupKey, promoted: true, signedBy: attacker)
        try change(ahead: 1, key: largestKey, promoted: false, signedBy: creator)
        expectCreatorsState(context, epoch: joinedEpoch + 1)

        try change(ahead: 3, key: groupKey, promoted: true, signedBy: coAdmin)
        #expect(context.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 3)
        #expect(context.groupStore.key(forGroupID: groupID) == groupKey)
    }

    @Test("A removal that takes me out too drops the group, and the creator can invite me again")
    func removalOfBothLetsTheCreatorInviteAgain() throws {
        let (context, coordinator) = try makeGroupWithAdmins()
        coordinator.handleGroupKeyUpdatePayload(
            from: member.peerID, payload: try memberState(epoch: joinedEpoch + 50, key: Data(count: 32))
        )
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try state(
            epoch: joinedEpoch + 1, key: largestKey, members: [creator, coAdmin].map(\.member),
            admins: [creator, coAdmin], signedBy: creator
        ))
        #expect(context.groupStore.group(withID: groupID) == nil)

        coordinator.handleGroupInvitePayload(from: creator.peerID, payload: try removal(of: member, epoch: joinedEpoch + 2))
        expectCreatorsState(context, epoch: joinedEpoch + 2)
    }

    @Test("Over Nostr, only the key that the creator's state names for the creator can send it")
    func creatorStateOverNostrComesFromTheCreatorsKey() throws {
        func named(_ identity: TestIdentity, _ nostrKey: String) -> GroupMember {
            var entry = identity.member
            entry.nostrPubkeyHex = nostrKey
            return entry
        }
        let creatorKey = String(repeating: "c1", count: 32)
        let memberKey = String(repeating: "a2", count: 32)
        let (context, coordinator) = try makeGroupWithAdmins()
        // The admin writes its own Nostr key into the creator's roster entry.
        coordinator.handleGroupKeyUpdatePayload(from: member.peerID, payload: try state(
            epoch: joinedEpoch + 5, key: Data(count: 32),
            members: [named(creator, memberKey), member.member, coAdmin.member, me.member],
            admins: [creator, member, coAdmin], signedBy: member
        ))
        let relayPeer = PeerID(str: "nostr_relay_peer")
        let others = [coAdmin.member, me.member]
        let unnamed = try removal(of: member, epoch: joinedEpoch + 1)
        let removal = try state(
            epoch: joinedEpoch + 1, key: largestKey, members: [named(creator, creatorKey)] + others,
            admins: [creator, coAdmin], signedBy: creator
        )

        context.senderNostrPubkeysByPeerID[relayPeer] = memberKey
        for payload in [removal, unnamed] {
            coordinator.handleGroupKeyUpdatePayload(from: relayPeer, payload: payload)
            #expect(context.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 5)
        }
        context.senderNostrPubkeysByPeerID[relayPeer] = creatorKey
        coordinator.handleGroupKeyUpdatePayload(from: relayPeer, payload: removal)
        expectCreatorsState(context, epoch: joinedEpoch + 1)
    }

    @Test("The creator's state wins over a co-admin's fingerprint under a key that the removed admin gave it")
    func creatorStateCorrectsASigningKey() throws {
        let (context, coordinator) = try makeGroupWithAdmins()
        let forged = coAdmin.impersonated(by: attacker)
        let others = [creator, member, me].map(\.member)
        // Taken out and put back with another signing key, then used to sign.
        coordinator.handleGroupKeyUpdatePayload(from: member.peerID, payload: try state(
            epoch: joinedEpoch + 1, key: groupKey, members: others, admins: [creator, member], signedBy: member
        ))
        coordinator.handleGroupKeyUpdatePayload(from: member.peerID, payload: try state(
            epoch: joinedEpoch + 2, key: groupKey, members: others + [forged], admins: [creator, member, coAdmin], signedBy: member
        ))
        let group = BitchatGroup(
            groupID: groupID, name: "trail crew", epoch: joinedEpoch + 3, members: others + [forged],
            creatorFingerprint: creator.fingerprint, adminFingerprints: [creator, member, coAdmin].map(\.fingerprint)
        )
        let signed = GroupStatePayload.makeSigned(
            group: group, key: groupKey, signerFingerprint: coAdmin.fingerprint, sign: attacker.sign
        )
        coordinator.handleGroupKeyUpdatePayload(from: coAdmin.peerID, payload: try #require(signed?.encode()))
        #expect(context.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 3)

        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(of: member, epoch: joinedEpoch + 1))
        expectCreatorsState(context, epoch: joinedEpoch + 1)
        #expect(context.groupStore.group(withID: groupID)?.members.contains(coAdmin.member) == true)
    }

    @Test("A stored group keeps its signer, and one stored before this rule gives way to nothing")
    func storedGroupKeepsItsSigner() throws {
        var held = BitchatGroup(
            groupID: groupID, name: "trail crew", epoch: joinedEpoch + 5, members: [creator, member, coAdmin, me].map(\.member),
            creatorFingerprint: creator.fingerprint, adminFingerprints: [creator, member, coAdmin].map(\.fingerprint)
        )
        var creators = held
        creators.adminFingerprints = [creator, coAdmin].map(\.fingerprint)
        func givesWay(atEpoch epoch: UInt32) throws -> Bool {
            creators.epoch = epoch
            let stored = try JSONDecoder().decode(BitchatGroup.self, from: JSONEncoder().encode(held))
            return stored.givesWay(toCreatorState: creators, localFingerprint: me.fingerprint)
        }
        #expect(try !givesWay(atEpoch: joinedEpoch + 1))

        held.stateSigner = member.fingerprint
        held.lastCreatorEpoch = joinedEpoch
        #expect(try !givesWay(atEpoch: joinedEpoch))
        #expect(try givesWay(atEpoch: joinedEpoch + 1))
        #expect(try givesWay(atEpoch: joinedEpoch + 5))
        // A higher epoch is an ordinary update.
        #expect(try !givesWay(atEpoch: joinedEpoch + 6))

        // The creator keeps this admin.
        held.stateSigner = coAdmin.fingerprint
        #expect(try !givesWay(atEpoch: joinedEpoch + 1))
    }
}

private extension TestIdentity {
    static let coAdmin = TestIdentity(seed: 0xB3, nickname: "co-admin")
}
