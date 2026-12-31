//
// GroupKeyRotationAndLinkingTests.swift
// bitchatTests
//
// Regression tests for:
// - Codex #2: Durable offline BLE group key rotation distribution, automatic
//   replay on BLE Noise reconnect, authenticated key-sync requests, and bounded
//   buffering of newer-epoch group messages.
// - Codex #3: End-to-end DeviceLinkingService confirmation in IdentitySyncSheetView
//   + automatic confirmation on inbound sibling NIP-17 self-copies + Matrix Dark
//   contrast & input hygiene in IdentitySyncSheetView.
// - Codex #5a: Autonomous CrewRadarStore coordinate expiry scrubbing when
//   CrewRadarSheetView is closed.
//

import BitFoundation
import Combine
import CryptoKit
import Foundation
import os
import Testing
@testable import bitchat

@Suite("Group Key Rotation, Device Linking & Crew Radar Expiry Fixes")
@MainActor
struct GroupKeyRotationAndLinkingTests {

    // MARK: - Helpers & Isolated Test Doubles

    private struct SimulatedBLEIdentity: Sendable {
        let fingerprint: String
        let nickname: String
        let signingKey: Curve25519.Signing.PrivateKey

        init(seed: UInt8, nickname: String) {
            self.fingerprint = Data(repeating: seed, count: 32).hexEncodedString()
            self.nickname = nickname
            self.signingKey = Curve25519.Signing.PrivateKey()
        }

        var peerID: PeerID {
            PeerID(str: String(fingerprint.prefix(16)))
        }

        var member: GroupMember {
            GroupMember(
                fingerprint: fingerprint,
                signingKey: signingKey.publicKey.rawRepresentation,
                nickname: nickname
            )
        }

        func sign(_ data: Data) -> Data? {
            try? signingKey.signature(for: data)
        }
    }

    @MainActor
    private final class SimulatedBLENodeContext: ChatGroupContext, ChatGroupNoiseSessionProviding {
        let identity: SimulatedBLEIdentity
        var nickname: String { identity.nickname }
        var myPeerID: PeerID { identity.peerID }
        var selectedPrivateChatPeer: PeerID?
        var isAppActive = true
        var isStealthMode = false
        var groupStore: GroupStore
        var groupOutboxStore: GroupOutboxStore?

        var connectedFingerprints: Set<String> = []
        var authenticatedFingerprints: Set<String> = []
        var knownIdentities: [PeerID: (fingerprint: String, signingKey: Data)] = [:]
        var nicknamesByPeerID: [PeerID: String] = [:]
        var peerIDsByNickname: [String: PeerID] = [:]
        var dmRelayConnected = false

        var triggeredHandshakes: [PeerID] = []
        var sentInvites: [(payload: Data, peerID: PeerID)] = []
        var sentKeyUpdates: [(payload: Data, peerID: PeerID)] = []
        var broadcastedGroupMessages: [Data] = []
        var appendedMessages: [(message: BitchatMessage, peerID: PeerID)] = []

        var onSendInvite: ((Data, PeerID) -> Void)?
        var onSendKeyUpdate: ((Data, PeerID) -> Void)?

        init(identity: SimulatedBLEIdentity, groupStore: GroupStore) {
            self.identity = identity
            self.groupStore = groupStore
        }

        func registerKnownPeer(_ peer: SimulatedBLEIdentity) {
            knownIdentities[peer.peerID] = (peer.fingerprint, peer.member.signingKey)
            nicknamesByPeerID[peer.peerID] = peer.nickname
            peerIDsByNickname[peer.nickname] = peer.peerID
        }

        func setBLELinkState(with peer: SimulatedBLEIdentity, connected: Bool, authenticated: Bool) {
            if connected {
                connectedFingerprints.insert(peer.fingerprint)
            } else {
                connectedFingerprints.remove(peer.fingerprint)
            }
            if connected && authenticated {
                authenticatedFingerprints.insert(peer.fingerprint)
            } else {
                authenticatedFingerprints.remove(peer.fingerprint)
            }
        }

        func myNoiseFingerprint() -> String { identity.fingerprint }
        func mySigningPublicKey() -> Data { identity.member.signingKey }
        func signWithNoiseKey(_ data: Data) -> Data? { identity.sign(data) }

        func getPeerIDForNickname(_ nickname: String) -> PeerID? { peerIDsByNickname[nickname] }
        func isPeerConnected(_ peerID: PeerID) -> Bool {
            guard let id = knownIdentities[peerID] else { return false }
            return connectedFingerprints.contains(id.fingerprint)
        }
        func peerNickname(for peerID: PeerID) -> String? { nicknamesByPeerID[peerID] }
        func meshFingerprint(for peerID: PeerID) -> String? {
            guard let id = knownIdentities[peerID],
                  authenticatedFingerprints.contains(id.fingerprint) else {
                return nil
            }
            return id.fingerprint
        }
        func cryptoIdentity(for peerID: PeerID) -> (fingerprint: String, signingKey: Data)? {
            knownIdentities[peerID]
        }
        func connectedPeerID(forFingerprint fingerprint: String) -> PeerID? {
            guard connectedFingerprints.contains(fingerprint) else { return nil }
            return PeerID(str: String(fingerprint.prefix(16)))
        }
        func isFingerprintBlocked(_ fingerprint: String) -> Bool { false }
        func isNostrDMRelayConnected() -> Bool { dmRelayConnected }

        func hasEstablishedNoiseSession(with peerID: PeerID) -> Bool {
            guard let id = knownIdentities[peerID] else { return false }
            return authenticatedFingerprints.contains(id.fingerprint)
        }

        func triggerHandshake(with peerID: PeerID) {
            triggeredHandshakes.append(peerID)
        }

        func sendGroupInvitePayload(_ payload: Data, to peerID: PeerID) {
            sentInvites.append((payload, peerID))
            onSendInvite?(payload, peerID)
        }

        func sendGroupKeyUpdatePayload(_ payload: Data, to peerID: PeerID) {
            sentKeyUpdates.append((payload, peerID))
            onSendKeyUpdate?(payload, peerID)
        }

        func broadcastGroupMessagePayload(_ payload: Data) {
            broadcastedGroupMessages.append(payload)
        }

        func privateMessages(for peerID: PeerID) -> [BitchatMessage] {
            appendedMessages.filter { $0.peerID == peerID }.map(\.message)
        }

        @discardableResult
        func appendPrivateMessage(_ message: BitchatMessage, to peerID: PeerID) -> Bool {
            guard !appendedMessages.contains(where: { $0.message.id == message.id && $0.peerID == peerID }) else {
                return false
            }
            appendedMessages.append((message, peerID))
            return true
        }

        func markPrivateChatUnread(_ peerID: PeerID) {}
        func cancelOutgoingMediaSends(forPeerID peerID: PeerID) {}
        func removePrivateChat(_ peerID: PeerID) {}
        func startPrivateChat(with peerID: PeerID) { selectedPrivateChatPeer = peerID }
        func endPrivateChat() { selectedPrivateChatPeer = nil }
        func addSystemMessage(_ content: String) {}
        func addLocalPrivateSystemMessage(_ content: String, to peerID: PeerID) {}
        func notifyPrivateMessage(from senderName: String, message: String, peerID: PeerID) {}
    }

    private func makeTestIdentityPayload() throws -> IdentityBackupPayload {
        let noise = Curve25519.KeyAgreement.PrivateKey()
        let ed = Curve25519.Signing.PrivateKey()
        let nostr = try NostrIdentity.generate()
        let seed = Data((1...32).map(UInt8.init))
        return IdentityBackupPayload(
            nickname: "alice",
            noiseStaticPrivateKey: noise.rawRepresentation,
            ed25519SigningPrivateKey: ed.rawRepresentation,
            nostrPrivateKey: nostr.privateKey,
            nostrDeviceSeed: seed,
            favorites: [],
            groups: []
        )
    }

    // MARK: - 1. Codex #2: Durable Offline BLE Group Key Rotation & Reconnect Replay

    @Test("Offline BLE member receives replayed rotated group key on reconnect and decrypts buffered + subsequent messages")
    func offlineBLEMemberRecoversRotatedKeyAndDecryptsMessagesOnReconnect() throws {
        let adminIdentity = SimulatedBLEIdentity(seed: 0xA1, nickname: "admin")
        let memberBIdentity = SimulatedBLEIdentity(seed: 0xB2, nickname: "bob")
        let memberCIdentity = SimulatedBLEIdentity(seed: 0xC3, nickname: "cara")

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("group-rotation-ble-\(UUID().uuidString)", isDirectory: true)
        let adminDiskURL = tempDir.appendingPathComponent("admin-groups.json")
        let suiteName = "audit.group.rotation.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let notificationCenter = NotificationCenter()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let clockLock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
        let now: @Sendable () -> Date = { clockLock.withLock { $0 } }

        let adminKeychain = MockKeychain()
        let adminStore = GroupStore(
            keychain: adminKeychain,
            fileURL: adminDiskURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        let memberBStore = GroupStore(keychain: MockKeychain(), persistsToDisk: false)

        let adminCtx = SimulatedBLENodeContext(identity: adminIdentity, groupStore: adminStore)
        let memberBCtx = SimulatedBLENodeContext(identity: memberBIdentity, groupStore: memberBStore)
        adminCtx.registerKnownPeer(memberBIdentity)
        adminCtx.registerKnownPeer(memberCIdentity)
        memberBCtx.registerKnownPeer(adminIdentity)

        var adminCoordinator = ChatGroupCoordinator(context: adminCtx, now: now)
        let memberBCoordinator = ChatGroupCoordinator(context: memberBCtx, now: now)

        // Wire live BLE Noise delivery when both peers are connected & authenticated.
        adminCtx.onSendInvite = { [weak memberBCtx, weak memberBCoordinator] payload, peerID in
            guard peerID == memberBIdentity.peerID,
                  memberBCtx?.hasEstablishedNoiseSession(with: adminIdentity.peerID) == true else { return }
            memberBCoordinator?.handleGroupInvitePayload(from: adminIdentity.peerID, payload: payload)
        }
        adminCtx.onSendKeyUpdate = { [weak memberBCtx, weak memberBCoordinator] payload, peerID in
            guard peerID == memberBIdentity.peerID,
                  memberBCtx?.hasEstablishedNoiseSession(with: adminIdentity.peerID) == true else { return }
            memberBCoordinator?.handleGroupKeyUpdatePayload(from: adminIdentity.peerID, payload: payload)
        }

        // 1. Admin A creates group and invites Member B while both are connected over BLE.
        adminCtx.setBLELinkState(with: memberBIdentity, connected: true, authenticated: true)
        memberBCtx.setBLELinkState(with: adminIdentity, connected: true, authenticated: true)

        guard case .success = adminCoordinator.createGroup(named: "summit") else {
            Issue.record("Expected group creation to succeed")
            return
        }
        let initialGroup = try #require(adminStore.groups.first)
        guard case .success = adminCoordinator.inviteMember(peerID: memberBIdentity.peerID, into: initialGroup.peerID) else {
            Issue.record("Expected initial invite of Member B to succeed")
            return
        }

        let memberBJoinedEpoch = try #require(memberBStore.group(withID: initialGroup.groupID)?.epoch)
        #expect(memberBJoinedEpoch == 2)
        #expect(adminStore.pendingKeyDeliveries(forGroupID: initialGroup.groupID).isEmpty)

        // 2. Member B goes completely offline over BLE. Admin A rotates the group key
        //    (inviting connected Member C -> epoch 3, then promoting Member C -> epoch 4)
        //    and broadcasts a group message under the rotated key!
        adminCtx.setBLELinkState(with: memberBIdentity, connected: false, authenticated: false)
        memberBCtx.setBLELinkState(with: adminIdentity, connected: false, authenticated: false)
        adminCtx.setBLELinkState(with: memberCIdentity, connected: true, authenticated: true)

        guard case .success = adminCoordinator.inviteMember(peerID: memberCIdentity.peerID, into: initialGroup.peerID) else {
            Issue.record("Expected invite of Member C to succeed")
            return
        }
        #expect(adminCoordinator.promoteCoAdmin(fingerprint: memberCIdentity.fingerprint, in: initialGroup.peerID))

        let rotatedEpoch = try #require(adminStore.group(withID: initialGroup.groupID)?.epoch)
        #expect(rotatedEpoch == 4)
        #expect(adminStore.pendingKeyDelivery(groupID: initialGroup.groupID, memberFingerprint: memberBIdentity.fingerprint) == .init(kind: .keyUpdate, epoch: 4))
        #expect(adminStore.pendingKeyDelivery(groupID: initialGroup.groupID, memberFingerprint: memberCIdentity.fingerprint) == nil)

        adminCoordinator.sendGroupMessage("camp moved to north ridge", to: initialGroup.peerID)
        let offlineSealedMessage = try #require(adminCtx.broadcastedGroupMessages.last)

        // 3. Simulate Admin A restarting from disk before Member B returns: durable
        //    pending key delivery must survive sealed on disk inside GroupStore!
        let reloadedAdminStore = GroupStore(
            keychain: adminKeychain,
            fileURL: adminDiskURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        #expect(reloadedAdminStore.pendingKeyDelivery(groupID: initialGroup.groupID, memberFingerprint: memberBIdentity.fingerprint) == .init(kind: .keyUpdate, epoch: 4))
        adminCtx.groupStore = reloadedAdminStore
        adminCoordinator = ChatGroupCoordinator(context: adminCtx, now: now)

        // 4. Member B walks back into BLE range: gossip delivers the epoch-4 encrypted
        //    message FIRST (while Member B is still on epoch 2), then BLE Noise authentication
        //    completes and triggers `replayPendingGroupKeyUpdates`!
        memberBCoordinator.handleGroupMessagePayload(offlineSealedMessage, timestamp: now())
        #expect(memberBCtx.privateMessages(for: initialGroup.peerID).isEmpty)
        #expect(memberBStore.group(withID: initialGroup.groupID)?.epoch == 2)

        adminCtx.setBLELinkState(with: memberBIdentity, connected: true, authenticated: true)
        memberBCtx.setBLELinkState(with: adminIdentity, connected: true, authenticated: true)
        adminCoordinator.replayPendingGroupKeyUpdates(
            forFingerprint: memberBIdentity.fingerprint,
            peerID: memberBIdentity.peerID
        )

        // 5. Assert pending key update replayed automatically, durable queue cleared,
        //    Member B upgraded to epoch 4, and buffered message decrypted immediately!
        #expect(reloadedAdminStore.pendingKeyDeliveries(forGroupID: initialGroup.groupID).isEmpty)
        #expect(memberBStore.group(withID: initialGroup.groupID)?.epoch == rotatedEpoch)
        #expect(memberBCtxMessages(memberBCtx, for: initialGroup.peerID) == ["camp moved to north ridge"])

        // Subsequent message under the rotated key also decrypts immediately.
        adminCoordinator.sendGroupMessage("water cache at marker 7", to: initialGroup.peerID)
        let liveSealedMessage = try #require(adminCtx.broadcastedGroupMessages.last)
        memberBCoordinator.handleGroupMessagePayload(liveSealedMessage, timestamp: now())
        #expect(memberBCtxMessages(memberBCtx, for: initialGroup.peerID) == [
            "camp moved to north ridge",
            "water cache at marker 7"
        ])
    }

    @Test("Authenticated key-sync request recovers rotated key for valid member, rejects removed member, and expires stale buffered messages")
    func authenticatedKeySyncRequestAndRemovedMemberExclusion() throws {
        let adminIdentity = SimulatedBLEIdentity(seed: 0xD1, nickname: "admin")
        let keptMember = SimulatedBLEIdentity(seed: 0xD2, nickname: "kept")
        let removedMember = SimulatedBLEIdentity(seed: 0xD3, nickname: "removed")

        let clockLock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_100_000))
        let now: @Sendable () -> Date = { clockLock.withLock { $0 } }

        let adminStore = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let keptStore = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let removedStore = GroupStore(keychain: MockKeychain(), persistsToDisk: false)

        let adminCtx = SimulatedBLENodeContext(identity: adminIdentity, groupStore: adminStore)
        let keptCtx = SimulatedBLENodeContext(identity: keptMember, groupStore: keptStore)
        let removedCtx = SimulatedBLENodeContext(identity: removedMember, groupStore: removedStore)
        for peer in [keptMember, removedMember] { adminCtx.registerKnownPeer(peer) }
        keptCtx.registerKnownPeer(adminIdentity)
        removedCtx.registerKnownPeer(adminIdentity)

        let adminCoord = ChatGroupCoordinator(context: adminCtx, now: now)
        let keptCoord = ChatGroupCoordinator(context: keptCtx, now: now)
        let removedCoord = ChatGroupCoordinator(context: removedCtx, now: now)

        adminCtx.onSendInvite = { payload, peerID in
            if peerID == keptMember.peerID {
                keptCoord.handleGroupInvitePayload(from: adminIdentity.peerID, payload: payload)
            } else if peerID == removedMember.peerID {
                removedCoord.handleGroupInvitePayload(from: adminIdentity.peerID, payload: payload)
            }
        }
        adminCtx.onSendKeyUpdate = { payload, peerID in
            if peerID == keptMember.peerID, keptCtx.hasEstablishedNoiseSession(with: adminIdentity.peerID) {
                keptCoord.handleGroupKeyUpdatePayload(from: adminIdentity.peerID, payload: payload)
            } else if peerID == removedMember.peerID, removedCtx.hasEstablishedNoiseSession(with: adminIdentity.peerID) {
                removedCoord.handleGroupKeyUpdatePayload(from: adminIdentity.peerID, payload: payload)
            }
        }
        keptCtx.onSendKeyUpdate = { payload, peerID in
            guard peerID == adminIdentity.peerID else { return }
            adminCoord.handleGroupKeyUpdatePayload(from: keptMember.peerID, payload: payload)
        }
        removedCtx.onSendKeyUpdate = { payload, peerID in
            guard peerID == adminIdentity.peerID else { return }
            adminCoord.handleGroupKeyUpdatePayload(from: removedMember.peerID, payload: payload)
        }

        // Connect all 3 and invite both members.
        adminCtx.setBLELinkState(with: keptMember, connected: true, authenticated: true)
        adminCtx.setBLELinkState(with: removedMember, connected: true, authenticated: true)
        keptCtx.setBLELinkState(with: adminIdentity, connected: true, authenticated: true)
        removedCtx.setBLELinkState(with: adminIdentity, connected: true, authenticated: true)

        _ = adminCoord.createGroup(named: "ops")
        let group = try #require(adminStore.groups.first)
        _ = adminCoord.inviteMember(peerID: keptMember.peerID, into: group.peerID)
        _ = adminCoord.inviteMember(peerID: removedMember.peerID, into: group.peerID)
        #expect(keptStore.group(withID: group.groupID)?.epoch == 3)
        #expect(removedStore.group(withID: group.groupID)?.epoch == 3)

        // Both members go offline; Admin removes `removedMember` -> rotates to epoch 4.
        adminCtx.setBLELinkState(with: keptMember, connected: false, authenticated: false)
        adminCtx.setBLELinkState(with: removedMember, connected: false, authenticated: false)
        keptCtx.setBLELinkState(with: adminIdentity, connected: false, authenticated: false)
        removedCtx.setBLELinkState(with: adminIdentity, connected: false, authenticated: false)

        _ = adminCoord.removeMember(fingerprint: removedMember.fingerprint, from: group.peerID)
        #expect(adminStore.group(withID: group.groupID)?.epoch == 4)
        // Removed member MUST NOT be tracked in durable pending key deliveries!
        #expect(adminStore.pendingKeyDelivery(groupID: group.groupID, memberFingerprint: removedMember.fingerprint) == nil)
        #expect(adminStore.pendingKeyDelivery(groupID: group.groupID, memberFingerprint: keptMember.fingerprint) == .init(kind: .keyUpdate, epoch: 4))

        adminCoord.sendGroupMessage("post-removal secret", to: group.peerID)
        let postRemovalSealed = try #require(adminCtx.broadcastedGroupMessages.last)

        // Suppose Admin's pending flag was cleared (simulating a dropped packet in flight),
        // and both members come back online and receive `postRemovalSealed` -> both send a
        // signed `GroupKeySyncRequestPayload` to Admin!
        adminStore.clearAllPendingKeyDeliveries(forGroupID: group.groupID)
        adminCtx.setBLELinkState(with: keptMember, connected: true, authenticated: true)
        adminCtx.setBLELinkState(with: removedMember, connected: true, authenticated: true)
        keptCtx.setBLELinkState(with: adminIdentity, connected: true, authenticated: true)
        removedCtx.setBLELinkState(with: adminIdentity, connected: true, authenticated: true)

        keptCoord.handleGroupMessagePayload(postRemovalSealed, timestamp: now())
        removedCoord.handleGroupMessagePayload(postRemovalSealed, timestamp: now())

        // Kept member gets the rotated key via key-sync response and decrypts the message;
        // removed member is rejected and never upgrades or decrypts!
        #expect(keptStore.group(withID: group.groupID)?.epoch == 4)
        #expect(memberBCtxMessages(keptCtx, for: group.peerID) == ["post-removal secret"])
        #expect(removedStore.group(withID: group.groupID)?.epoch == 3)
        #expect(memberBCtxMessages(removedCtx, for: group.peerID).isEmpty)

        // Verify TTL eviction (> 60s) of buffered future-epoch messages.
        adminCtx.setBLELinkState(with: keptMember, connected: false, authenticated: false)
        keptCtx.setBLELinkState(with: adminIdentity, connected: false, authenticated: false)
        let freshPeer = SimulatedBLEIdentity(seed: 0xD4, nickname: "fresh")
        adminCtx.registerKnownPeer(freshPeer)
        adminCtx.setBLELinkState(with: freshPeer, connected: true, authenticated: true)
        _ = adminCoord.inviteMember(peerID: freshPeer.peerID, into: group.peerID)
        adminCoord.sendGroupMessage("expires-after-60s", to: group.peerID)
        let expiringSealed = try #require(adminCtx.broadcastedGroupMessages.last)

        keptCoord.handleGroupMessagePayload(expiringSealed, timestamp: now())
        clockLock.withLock { $0 = $0.addingTimeInterval(ChatGroupCoordinator.bufferedMessageTTLSeconds + 5) }

        adminCtx.setBLELinkState(with: keptMember, connected: true, authenticated: true)
        keptCtx.setBLELinkState(with: adminIdentity, connected: true, authenticated: true)
        adminCoord.replayPendingGroupKeyUpdates(forFingerprint: keptMember.fingerprint, peerID: keptMember.peerID)
        #expect(keptStore.group(withID: group.groupID)?.epoch == 5)
        #expect(!memberBCtxMessages(keptCtx, for: group.peerID).contains("expires-after-60s"))
    }

    @Test("Repeated newer-epoch envelopes send at most one key-sync request per admin per cooldown")
    func forgedEnvelopeStreamKeepsKeySyncCooldown() throws {
        let adminIdentity = SimulatedBLEIdentity(seed: 0xE1, nickname: "admin")
        let memberIdentity = SimulatedBLEIdentity(seed: 0xE2, nickname: "member")

        let clockLock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_200_000))
        let now: @Sendable () -> Date = { clockLock.withLock { $0 } }

        let adminStore = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let memberStore = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let adminCtx = SimulatedBLENodeContext(identity: adminIdentity, groupStore: adminStore)
        let memberCtx = SimulatedBLENodeContext(identity: memberIdentity, groupStore: memberStore)
        adminCtx.registerKnownPeer(memberIdentity)
        memberCtx.registerKnownPeer(adminIdentity)
        let adminCoord = ChatGroupCoordinator(context: adminCtx, now: now)
        let memberCoord = ChatGroupCoordinator(context: memberCtx, now: now)

        adminCtx.onSendInvite = { payload, peerID in
            guard peerID == memberIdentity.peerID else { return }
            memberCoord.handleGroupInvitePayload(from: adminIdentity.peerID, payload: payload)
        }
        adminCtx.onSendKeyUpdate = { payload, peerID in
            guard peerID == memberIdentity.peerID else { return }
            memberCoord.handleGroupKeyUpdatePayload(from: adminIdentity.peerID, payload: payload)
        }
        memberCtx.onSendKeyUpdate = { payload, peerID in
            guard peerID == adminIdentity.peerID else { return }
            adminCoord.handleGroupKeyUpdatePayload(from: memberIdentity.peerID, payload: payload)
        }
        adminCtx.setBLELinkState(with: memberIdentity, connected: true, authenticated: true)
        memberCtx.setBLELinkState(with: adminIdentity, connected: true, authenticated: true)

        _ = adminCoord.createGroup(named: "ops")
        let group = try #require(adminStore.groups.first)
        _ = adminCoord.inviteMember(peerID: memberIdentity.peerID, into: group.peerID)
        let joined = try #require(memberStore.group(withID: group.groupID))

        // An envelope at a newer epoch that this member cannot open.
        let newerEpochEnvelope = try GroupMessageEnvelope(
            groupID: joined.groupID,
            epoch: joined.epoch + 1,
            nonce: Data(repeating: 0x01, count: 12),
            ciphertext: Data(repeating: 0x02, count: 48)
        ).encode()
        func requestsToAdmin() -> Int {
            memberCtx.sentKeyUpdates.filter { $0.peerID == adminIdentity.peerID }.count
        }

        // Each request gets the admin's unchanged state as the answer. That
        // answer must not restart the requests.
        for _ in 0..<5 {
            memberCoord.handleGroupMessagePayload(newerEpochEnvelope, timestamp: now())
        }
        #expect(requestsToAdmin() == 1)
        #expect(memberStore.group(withID: group.groupID)?.epoch == joined.epoch)

        let cooldown = GroupMessageInbox.keySyncRequestCooldownSeconds
        clockLock.withLock { $0 = $0.addingTimeInterval(cooldown + 1) }
        memberCoord.handleGroupMessagePayload(newerEpochEnvelope, timestamp: now())
        #expect(requestsToAdmin() == 2)
    }

    @Test("An invite with unsigned TLV 0x08 from a v2.0.0/v2.1.0 admin applies without its routing")
    func olderAdminInviteAppliesWithoutUnsignedRouting() throws {
        let adminIdentity = SimulatedBLEIdentity(seed: 0xF1, nickname: "admin")
        let memberIdentity = SimulatedBLEIdentity(seed: 0xF2, nickname: "member")
        let adminNostrHex = try NostrIdentity.generate().publicKeyHex

        let memberStore = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let memberCtx = SimulatedBLENodeContext(identity: memberIdentity, groupStore: memberStore)
        memberCtx.registerKnownPeer(adminIdentity)
        memberCtx.setBLELinkState(with: adminIdentity, connected: true, authenticated: true)
        let memberCoord = ChatGroupCoordinator(context: memberCtx)

        // The shape v2.0.0 and v2.1.0 send: the creator's Nostr key in TLV 0x08
        // and only the legacy signature, no TLV 0x0C.
        var adminMember = adminIdentity.member
        adminMember.nostrPubkeyHex = adminNostrHex
        let members = [adminMember, memberIdentity.member]
        let groupID = Data(repeating: 0x5A, count: BitchatGroup.groupIDLength)
        let key = Data(repeating: 0x33, count: BitchatGroup.keyLength)
        let rosterBlob = try #require(GroupRosterCoding.encode(members))
        let legacySignature = try #require(adminIdentity.sign(GroupStatePayload.signingContent(
            groupID: groupID, epoch: 1, key: key, rosterBlob: rosterBlob, name: "field"
        )))
        let invite = try #require(GroupStatePayload(
            groupID: groupID,
            name: "field",
            key: key,
            epoch: 1,
            members: members,
            creatorFingerprint: adminIdentity.fingerprint,
            signature: legacySignature,
            signatureV3: nil
        ).encode())
        let fields = try #require(GroupTLV.parse(invite))
        #expect(fields.contains { $0.0 == 0x08 })
        #expect(!fields.contains { $0.0 == 0x0C })

        memberCoord.handleGroupInvitePayload(from: adminIdentity.peerID, payload: invite)

        let joined = try #require(memberStore.group(withID: groupID))
        #expect(joined.epoch == 1)
        #expect(memberStore.key(forGroupID: groupID) == key)
        // The unsigned routing is never used.
        #expect(joined.members.allSatisfy { $0.nostrPubkeyHex == nil })
    }

    /// Group state in the shape v2.1.0 sends for a group with two admins: the v2
    /// signature, the signer's Nostr key in TLV 0x08, no TLV 0x0C.
    private func v210CoAdminState(
        of group: BitchatGroup,
        key: Data,
        signer: SimulatedBLEIdentity
    ) throws -> Data {
        let signerNostrHex = try NostrIdentity.generate().publicKeyHex
        let members = group.members.map { member in
            var copy = member
            if member.fingerprint == signer.fingerprint { copy.nostrPubkeyHex = signerNostrHex }
            return copy
        }
        let rosterBlob = try #require(GroupRosterCoding.encode(members))
        let v2Signature = try #require(signer.sign(GroupStatePayload.signingContentV2(
            groupID: group.groupID,
            epoch: group.epoch,
            key: key,
            rosterBlob: rosterBlob,
            name: group.name,
            adminFingerprints: group.adminFingerprints,
            signerFingerprint: signer.fingerprint,
            crewModeEnabled: group.crewModeEnabled
        )))
        let state = try #require(GroupStatePayload(
            groupID: group.groupID,
            name: group.name,
            key: key,
            epoch: group.epoch,
            members: members,
            creatorFingerprint: group.creatorFingerprint,
            adminFingerprints: group.adminFingerprints,
            signerFingerprint: signer.fingerprint,
            crewModeEnabled: group.crewModeEnabled,
            signature: v2Signature,
            signatureV3: nil
        ).encode())
        let fields = try #require(GroupTLV.parse(state))
        #expect(fields.contains { $0.type == 0x08 })
        #expect(!fields.contains { $0.type == 0x0C })
        return state
    }

    @Test("A co-admin group invite from a v2.1.0 admin applies", arguments: [false, true])
    func olderCoAdminGroupInviteApplies(coAdminSigns: Bool) throws {
        let founder = SimulatedBLEIdentity(seed: 0xE4, nickname: "founder")
        let coAdmin = SimulatedBLEIdentity(seed: 0xE5, nickname: "co-admin")
        let memberIdentity = SimulatedBLEIdentity(seed: 0xE6, nickname: "member")
        let signer = coAdminSigns ? coAdmin : founder

        let memberStore = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let memberCtx = SimulatedBLENodeContext(identity: memberIdentity, groupStore: memberStore)
        memberCtx.registerKnownPeer(signer)
        memberCtx.setBLELinkState(with: signer, connected: true, authenticated: true)
        let memberCoord = ChatGroupCoordinator(context: memberCtx)

        let group = BitchatGroup(
            groupID: Data(repeating: 0x5B, count: BitchatGroup.groupIDLength),
            name: "field",
            epoch: 1,
            members: [founder.member, coAdmin.member, memberIdentity.member],
            creatorFingerprint: founder.fingerprint,
            adminFingerprints: [founder.fingerprint, coAdmin.fingerprint]
        )
        let key = Data(repeating: 0x34, count: BitchatGroup.keyLength)

        memberCoord.handleGroupInvitePayload(
            from: signer.peerID,
            payload: try v210CoAdminState(of: group, key: key, signer: signer)
        )

        let joined = try #require(memberStore.group(withID: group.groupID))
        #expect(joined.creatorFingerprint == founder.fingerprint)
        #expect(joined.adminFingerprints == group.adminFingerprints)
        #expect(memberStore.key(forGroupID: group.groupID) == key)
        // The unsigned routing is never used.
        #expect(joined.members.allSatisfy { $0.nostrPubkeyHex == nil })
    }

    @Test("State without v3 from a co-admin cannot change the creator of a stored group")
    func coAdminStateWithoutV3KeepsStoredCreator() throws {
        let founder = SimulatedBLEIdentity(seed: 0xE7, nickname: "founder")
        let coAdmin = SimulatedBLEIdentity(seed: 0xE8, nickname: "co-admin")
        let memberIdentity = SimulatedBLEIdentity(seed: 0xE9, nickname: "member")

        let memberStore = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let memberCtx = SimulatedBLENodeContext(identity: memberIdentity, groupStore: memberStore)
        for admin in [founder, coAdmin] {
            memberCtx.registerKnownPeer(admin)
            memberCtx.setBLELinkState(with: admin, connected: true, authenticated: true)
        }
        let memberCoord = ChatGroupCoordinator(context: memberCtx)

        func group(epoch: UInt32, creator: SimulatedBLEIdentity) -> BitchatGroup {
            BitchatGroup(
                groupID: Data(repeating: 0x5C, count: BitchatGroup.groupIDLength),
                name: "field",
                epoch: epoch,
                members: [founder.member, coAdmin.member, memberIdentity.member],
                creatorFingerprint: creator.fingerprint,
                adminFingerprints: [founder.fingerprint, coAdmin.fingerprint]
            )
        }
        let firstKey = Data(repeating: 0x35, count: BitchatGroup.keyLength)
        let nextKey = Data(repeating: 0x36, count: BitchatGroup.keyLength)
        let invited = group(epoch: 1, creator: founder)
        memberCoord.handleGroupInvitePayload(
            from: founder.peerID,
            payload: try v210CoAdminState(of: invited, key: firstKey, signer: founder)
        )
        let joined = try #require(memberStore.group(withID: invited.groupID))

        // The v2 signature does not cover the creator, so it is valid here too.
        memberCoord.handleGroupKeyUpdatePayload(
            from: coAdmin.peerID,
            payload: try v210CoAdminState(of: group(epoch: 2, creator: coAdmin), key: nextKey, signer: coAdmin)
        )
        #expect(memberStore.group(withID: invited.groupID) == joined)
        #expect(memberStore.key(forGroupID: invited.groupID) == firstKey)

        // The same update with the real creator applies.
        memberCoord.handleGroupKeyUpdatePayload(
            from: coAdmin.peerID,
            payload: try v210CoAdminState(of: group(epoch: 2, creator: founder), key: nextKey, signer: coAdmin)
        )
        #expect(memberStore.group(withID: invited.groupID)?.epoch == 2)
        #expect(memberStore.key(forGroupID: invited.groupID) == nextKey)
    }

    @Test("ChatViewModel+Delegates triggers lazy handshake on BLE connect and replays pending group key update once authenticated")
    func chatViewModelDelegatesTriggersHandshakeAndReplaysGroupKeyOnBLEReconnect() throws {
        let suiteName = "audit.group.vm.delegates.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = MockKeychain()
        let bridge = NostrIdentityBridge(keychain: keychain)
        let identityManager = SecureIdentityStateManager(keychain)
        let transport = MockTransport()
        let locationManager = LocationChannelManager(storage: defaults)

        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: bridge,
            identityManager: identityManager,
            transport: transport,
            locationManager: locationManager,
            userDefaults: defaults,
            panicNetworkLifecycle: .noop
        )

        // Register offline BLE-only Member B in identityManager, connect & authenticate to invite, then disconnect.
        let bobNoiseKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let bobSigningKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let bobFingerprint = bobNoiseKey.sha256Fingerprint()
        let bobShortID = PeerID(str: String(bobFingerprint.prefix(16)))
        identityManager.upsertCryptographicIdentity(
            fingerprint: bobFingerprint,
            noisePublicKey: bobNoiseKey,
            signingPublicKey: bobSigningKey,
            claimedNickname: "bob"
        )

        transport.connectedPeers.insert(bobShortID)
        transport.peerFingerprints[bobShortID] = bobFingerprint
        transport.peerNicknames[bobShortID] = "bob"
        transport.peerNoiseStates[bobShortID] = .established

        _ = viewModel.groupCoordinator.createGroup(named: "field-ops")
        let group = try #require(viewModel.groupStore.groups.first)
        guard case .success = viewModel.groupCoordinator.inviteMember(peerID: bobShortID, into: group.peerID) else {
            Issue.record("Expected invite of Bob to succeed")
            return
        }
        #expect(viewModel.groupStore.pendingKeyDeliveries(forGroupID: group.groupID).isEmpty)

        // Bob goes offline; Admin promotes Bob to co-admin (rotates key -> epoch 3) while Bob is offline.
        transport.simulateDisconnect(bobShortID)
        transport.peerNoiseStates.removeValue(forKey: bobShortID)
        transport.peerFingerprints.removeValue(forKey: bobShortID)
        transport.resetRecordings()

        #expect(viewModel.groupCoordinator.promoteCoAdmin(fingerprint: bobFingerprint, in: group.peerID))
        #expect(viewModel.groupStore.pendingKeyDelivery(groupID: group.groupID, memberFingerprint: bobFingerprint) == .init(kind: .keyUpdate, epoch: 3))
        #expect(transport.sentGroupKeyUpdates.isEmpty)

        // Step A: Bob comes back into BLE range (short peerID connects BEFORE Noise handshake finishes).
        // ChatViewModel+Delegates must immediately trigger a lazy Noise handshake AND keep pending delivery!
        transport.simulateConnect(bobShortID, nickname: "bob")
        #expect(transport.triggeredHandshakes.contains(bobShortID))
        #expect(viewModel.groupStore.pendingKeyDelivery(groupID: group.groupID, memberFingerprint: bobFingerprint) == .init(kind: .keyUpdate, epoch: 3))
        #expect(transport.sentGroupKeyUpdates.isEmpty)

        // Step B: Noise session authentication finishes -> ChatViewModel+Delegates replays `groupKeyUpdate`
        // and clears the durable pending key delivery!
        transport.peerFingerprints[bobShortID] = bobFingerprint
        transport.peerNoiseStates[bobShortID] = .established
        viewModel.didReceiveTransportEvent(.peerListUpdated([bobShortID]))

        #expect(transport.sentGroupKeyUpdates.count == 1)
        #expect(transport.sentGroupKeyUpdates.first?.1 == bobShortID)
        let decodedReplay = try #require(GroupStatePayload.decode(transport.sentGroupKeyUpdates[0].0))
        #expect(decodedReplay.groupID == group.groupID)
        #expect(decodedReplay.epoch == 3)
        #expect(viewModel.groupStore.pendingKeyDeliveries(forGroupID: group.groupID).isEmpty)
    }

    private func memberBCtxMessages(_ ctx: SimulatedBLENodeContext, for peerID: PeerID) -> [String] {
        ctx.privateMessages(for: peerID).map(\.content)
    }

    // MARK: - 2. Codex #3: End-to-End DeviceLinkingService Confirmation + Sibling Self-Copy

    @Test("Explicit IdentitySyncSheetView offer confirmation enables hasLinkedDevices and shouldPublishMultiDeviceSelfCopies")
    func explicitIdentitySyncConfirmationEnablesMultiDeviceSelfCopySync() throws {
        let suiteName = "audit.linking.explicit.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let notificationCenter = NotificationCenter()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = MockKeychain()
        let bridge = NostrIdentityBridge(keychain: keychain)
        let identityManager = SecureIdentityStateManager(keychain)
        let transport = MockTransport()
        let locationManager = LocationChannelManager(storage: defaults)
        _ = try bridge.importNostrIdentity(try NostrIdentity.generate())

        let linkingService = DeviceLinkingService(
            keychain: keychain,
            notificationCenter: notificationCenter
        )
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: bridge,
            identityManager: identityManager,
            transport: transport,
            locationManager: locationManager,
            userDefaults: defaults,
            panicNetworkLifecycle: .noop
        )
        let conversationModel = PrivateConversationModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            linkingService: linkingService,
            notificationCenter: notificationCenter
        )
        let nostrTransport = try #require(viewModel.messageRouter.nostrTransport)

        let samplePeer = PeerID(str: "0123456789abcdef")

        #expect(!linkingService.hasLinkedDevices)
        #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(samplePeer) == false)

        // 1. Device A generates a 5-minute link offer: pending offer alone must NOT enable self-copy fanout.
        let payload = try makeTestIdentityPayload()
        let offer = try linkingService.createLinkOffer(
            payload: payload,
            sourceDeviceName: "Alice Mac",
            sourcePlatform: "macOS"
        )
        #expect(linkingService.hasPendingLinkOffer)
        #expect(!linkingService.hasLinkedDevices)
        #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(samplePeer) == false)

        // 2. Confirm via the production IdentitySyncSheetView confirmation path:
        //    must promote the pending offer AND synchronously enable `shouldPublishMultiDeviceSelfCopies`!
        let didConfirm = IdentitySyncSheetView.confirmPendingOffer(
            id: offer.id,
            linkingService: linkingService
        )
        #expect(didConfirm)
        #expect(!linkingService.hasPendingLinkOffer)
        #expect(linkingService.hasLinkedDevices)
        #expect(linkingService.linkedDevices.map(\.id) == [offer.id])
        #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(samplePeer) == true)

        // 3. Unlinking the device immediately disables multi-device self-copy sync.
        linkingService.removeLinkedDevice(id: offer.id)
        #expect(!linkingService.hasLinkedDevices)
        #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(samplePeer) == false)
        _ = conversationModel // keep PrivateConversationModel alive across NotificationCenter observation
    }

    @Test("Inbound sibling NIP-17 self-copy in NostrInboundPipeline automatically confirms pending link offer and enables self-copies")
    func siblingSelfCopyInNostrInboundPipelineAutoConfirmsPendingOffer() async throws {
        let suiteName = "audit.linking.selfcopy.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let notificationCenter = NotificationCenter()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let clockLock = OSAllocatedUnfairLock(initialState: Date())
        let keychain = MockKeychain()
        let bridge = NostrIdentityBridge(keychain: keychain)
        let identityManager = SecureIdentityStateManager(keychain)
        let transport = MockTransport()
        let locationManager = LocationChannelManager(storage: defaults)

        let sharedAccount = try NostrIdentity.generate()
        let peerAccount = try NostrIdentity.generate()
        _ = try bridge.importNostrIdentity(sharedAccount)

        let linkingService = DeviceLinkingService(
            keychain: keychain,
            now: { clockLock.withLock { $0 } },
            notificationCenter: notificationCenter
        )
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: bridge,
            identityManager: identityManager,
            transport: transport,
            locationManager: locationManager,
            userDefaults: defaults,
            panicNetworkLifecycle: .noop
        )
        let conversationModel = PrivateConversationModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            linkingService: linkingService,
            notificationCenter: notificationCenter
        )
        let nostrTransport = try #require(viewModel.messageRouter.nostrTransport)

        // 1. Device A creates a link offer and user closes IdentitySyncSheetView without tapping Confirm.
        let peerConvKey = PeerID(nostr_: peerAccount.publicKeyHex)
        let payload = try makeTestIdentityPayload()
        let offer = try linkingService.createLinkOffer(
            payload: payload,
            sourceDeviceName: "Alice iPhone",
            sourcePlatform: "iOS"
        )
        #expect(linkingService.hasPendingLinkOffer)
        #expect(!linkingService.hasLinkedDevices)
        #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(peerConvKey) == false)

        let pipelineCtx = IsolatedSelfCopyPipelineContext(accountIdentity: sharedAccount)
        let pipeline = NostrInboundPipeline(
            context: pipelineCtx,
            presence: GeoPresenceTracker(context: pipelineCtx),
            peerInteropStore: NostrPeerInteropStore(),
            linkingService: linkingService
        )

        // An ordinary inbound DM from a third-party peer must NOT confirm the pending link offer.
        let externalDM = try NostrProtocol.createNIP17PrivateMessage(
            content: "hi from bob",
            recipientPubkey: sharedAccount.publicKeyHex,
            senderIdentity: peerAccount
        )
        await pipeline.processNostrMessage(externalDM)
        #expect(!linkingService.hasLinkedDevices)
        #expect(linkingService.hasPendingLinkOffer)
        #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(peerConvKey) == false)

        // 2. Sibling Device B sends its first DM and publishes an authenticated NIP-17 self-copy:
        //    NostrInboundPipeline must automatically confirm the pending offer and enable self-copy sync!
        let siblingSelfCopy = try NostrProtocol.createNIP17SelfCopy(
            content: "sent from my linked mac",
            peerRecipientPubkey: peerAccount.publicKeyHex,
            senderIdentity: sharedAccount,
            originalMessageID: "sibling-msg-1",
            peerWireMode: .standardNIP17Plaintext
        )
        await pipeline.processNostrMessage(siblingSelfCopy)

        #expect(linkingService.hasLinkedDevices)
        #expect(!linkingService.hasPendingLinkOffer)
        #expect(linkingService.linkedDevices.map(\.id) == [offer.id])
        #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(peerConvKey) == true)
        #expect(pipelineCtx.receivedSelfCopyIDs == ["sibling-msg-1"])

        // 3. Even if no pending offer exists (e.g. >5 min elapsed after pairing before Device B
        //    sent its first message), an authenticated sibling self-copy still activates sync!
        linkingService.resetForPanic()
        #expect(!linkingService.hasLinkedDevices)
        #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(peerConvKey) == false)

        let lateSelfCopy = try NostrProtocol.createNIP17SelfCopy(
            content: "sent 20 minutes later",
            peerRecipientPubkey: peerAccount.publicKeyHex,
            senderIdentity: sharedAccount,
            originalMessageID: "sibling-msg-2",
            peerWireMode: .standardNIP17Plaintext
        )
        await pipeline.processNostrMessage(lateSelfCopy)
        #expect(linkingService.hasLinkedDevices)
        #expect(linkingService.linkedDevices.map(\.id) == ["implicit-sibling-v1"])
        #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(peerConvKey) == true)
        _ = conversationModel
    }

    private func makeSelfCopyTestNostrTransport(
        keychain: MockKeychain,
        idBridge: NostrIdentityBridge,
        notificationCenter: NotificationCenter,
        sender: NostrIdentity,
        peers: [(noiseKey: Data, npub: String, nickname: String)],
        sentEventsLock: OSAllocatedUnfairLock<[NostrEvent]>
    ) -> NostrTransport {
        let now = Date()
        let favorites = Dictionary(uniqueKeysWithValues: peers.map { peer in
            (
                peer.noiseKey,
                FavoritesPersistenceService.FavoriteRelationship(
                    peerNoisePublicKey: peer.noiseKey,
                    peerNostrPublicKey: peer.npub,
                    peerNickname: peer.nickname,
                    isFavorite: true,
                    theyFavoritedUs: true,
                    favoritedAt: now,
                    lastUpdated: now
                )
            )
        })
        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: notificationCenter,
                loadFavorites: { favorites },
                favoriteStatusForNoiseKey: { favorites[$0] },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { event in sentEventsLock.withLock { $0.append(event) } },
                sendEventImmediately: { event, completion in
                    sentEventsLock.withLock { $0.append(event) }
                    completion(true)
                },
                scheduleAfter: { _, _ in },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                peerInteropStore: NostrPeerInteropStore()
            )
        )
        transport.senderPeerID = PeerID(str: "0123456789abcdef")
        return transport
    }

    @Test("Stealth Mode and global RAM-only persistence suppress NIP-17 self-copies even with linked devices or inbound sibling copies")
    func stealthAndRamOnlySuppressMultiDeviceSelfCopies() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = "linking.stealth.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            let notificationCenter = NotificationCenter()
            defer {
                DeviceLinkingService.shared.resetForPanic()
                NostrPeerInteropStore.shared.resetForPanic()
                defaults.removePersistentDomain(forName: suiteName)
            }

            let keychain = MockKeychain()
            let bridge = NostrIdentityBridge(keychain: keychain)
            let identityManager = SecureIdentityStateManager(keychain)
            let locationManager = LocationChannelManager(storage: defaults)
            let sharedAccount = try NostrIdentity.generate()
            let bobNostr = try NostrIdentity.generate()
            _ = try bridge.importNostrIdentity(sharedAccount)

            let bobNoiseKey = TestHelpers.generateRandomData(length: 32)
            let bobPeerID = PeerID(hexData: bobNoiseKey)

            let sentEventsLock = OSAllocatedUnfairLock(initialState: [NostrEvent]())
            let nostrTransport = makeSelfCopyTestNostrTransport(
                keychain: keychain,
                idBridge: bridge,
                notificationCenter: notificationCenter,
                sender: sharedAccount,
                peers: [(noiseKey: bobNoiseKey, npub: bobNostr.npub, nickname: "Bob")],
                sentEventsLock: sentEventsLock
            )

            let linkingService = DeviceLinkingService(
                keychain: keychain,
                notificationCenter: notificationCenter
            )
            let offer = try linkingService.createLinkOffer(
                payload: try makeTestIdentityPayload(),
                sourceDeviceName: "Alice Mac",
                sourcePlatform: "macOS"
            )
            #expect(IdentitySyncSheetView.confirmPendingOffer(id: offer.id, linkingService: linkingService))

            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: bridge,
                identityManager: identityManager,
                transport: MockTransport(),
                locationManager: locationManager,
                userDefaults: defaults,
                nostrTransport: nostrTransport,
                panicNetworkLifecycle: .noop
            )
            let conversationModel = PrivateConversationModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                linkingService: linkingService,
                notificationCenter: notificationCenter
            )

            // 1. Everyday Mode + persistence enabled -> self-copy publishes normally.
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(bobPeerID) == true)
            let confirmedCount = OSAllocatedUnfairLock(initialState: 0)
            nostrTransport.sendPrivateMessageConfirmed("everyday hello", to: bobPeerID, messageID: "msg-everyday-1", timestamp: nil) { accepted, _ in
                if accepted { confirmedCount.withLock { $0 += 1 } }
            }
            let sentEveryday = await TestHelpers.waitUntil(
                { confirmedCount.withLock { $0 == 1 } && sentEventsLock.withLock { $0.count == 2 } },
                timeout: TestConstants.settleTimeout
            )
            try #require(sentEveryday)

            // 2. Switch to Stealth Mode -> policy flips immediately and no self-copy is published.
            PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: notificationCenter)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(bobPeerID) == false)

            sentEventsLock.withLock { $0.removeAll() }
            nostrTransport.sendPrivateMessageConfirmed("stealth secret", to: bobPeerID, messageID: "msg-stealth-1", timestamp: nil) { accepted, _ in
                if accepted { confirmedCount.withLock { $0 += 1 } }
            }
            let sentStealth = await TestHelpers.waitUntil(
                { confirmedCount.withLock { $0 == 2 } && sentEventsLock.withLock { $0.count == 1 } },
                timeout: TestConstants.settleTimeout
            )
            try #require(sentStealth)
            #expect(sentEventsLock.withLock { $0.count == 1 })

            // 3. An inbound sibling self-copy received while in Stealth Mode must NOT re-enable outbound self-copies.
            viewModel.noteAuthenticatedSiblingSelfCopyReceived()
            #expect(DeviceLinkingService.shared.hasLinkedDevices)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(bobPeerID) == false)

            sentEventsLock.withLock { $0.removeAll() }
            nostrTransport.sendPrivateMessageConfirmed("stealth after sibling", to: bobPeerID, messageID: "msg-stealth-2", timestamp: nil) { accepted, _ in
                if accepted { confirmedCount.withLock { $0 += 1 } }
            }
            let sentStealthAfterSibling = await TestHelpers.waitUntil(
                { confirmedCount.withLock { $0 == 3 } && sentEventsLock.withLock { $0.count == 1 } },
                timeout: TestConstants.settleTimeout
            )
            try #require(sentStealthAfterSibling)
            #expect(sentEventsLock.withLock { $0.count == 1 })

            // Rebind back to the isolated linkingService for the rest of the test.
            _ = conversationModel.refreshMultiDeviceSelfCopySync()

            // 4. Returning to Everyday Mode restores self-copy sync; disabling global history persistence suppresses it again.
            PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: notificationCenter)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(bobPeerID) == true)

            PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: notificationCenter)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(bobPeerID) == false)

            sentEventsLock.withLock { $0.removeAll() }
            nostrTransport.sendPrivateMessageConfirmed("ram only secret", to: bobPeerID, messageID: "msg-ram-1", timestamp: nil) { accepted, _ in
                if accepted { confirmedCount.withLock { $0 += 1 } }
            }
            let sentRamOnly = await TestHelpers.waitUntil(
                { confirmedCount.withLock { $0 == 4 } && sentEventsLock.withLock { $0.count == 1 } },
                timeout: TestConstants.settleTimeout
            )
            try #require(sentRamOnly)
            #expect(sentEventsLock.withLock { $0.count == 1 })

            PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults, notificationCenter: notificationCenter)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(bobPeerID) == true)
            _ = conversationModel
        }
    }

    @Test("Per-chat RAM-only and disappearing timers suppress self-copies across aliases and locked history load")
    func perChatTimersAndAliasesSuppressMultiDeviceSelfCopies() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = "linking.timers.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            let notificationCenter = NotificationCenter()
            defer {
                NostrPeerInteropStore.shared.resetForPanic()
                defaults.removePersistentDomain(forName: suiteName)
            }

            let keychain = MockKeychain()
            let bridge = NostrIdentityBridge(keychain: keychain)
            let identityManager = SecureIdentityStateManager(keychain)
            let locationManager = LocationChannelManager(storage: defaults)
            let sharedAccount = try NostrIdentity.generate()
            let bobNostr = try NostrIdentity.generate()
            let carolNostr = try NostrIdentity.generate()
            _ = try bridge.importNostrIdentity(sharedAccount)

            let bobNoiseKey = TestHelpers.generateRandomData(length: 32)
            let bobStable = PeerID(hexData: bobNoiseKey)
            let bobShort = PeerID(publicKey: bobNoiseKey)
            let bobAccount = PeerID(nostr_: bobNostr.publicKeyHex)
            let carolNoiseKey = TestHelpers.generateRandomData(length: 32)
            let carolStable = PeerID(hexData: carolNoiseKey)

            let sentEventsLock = OSAllocatedUnfairLock(initialState: [NostrEvent]())
            let nostrTransport = makeSelfCopyTestNostrTransport(
                keychain: keychain,
                idBridge: bridge,
                notificationCenter: notificationCenter,
                sender: sharedAccount,
                peers: [
                    (noiseKey: bobNoiseKey, npub: bobNostr.npub, nickname: "Bob"),
                    (noiseKey: carolNoiseKey, npub: carolNostr.npub, nickname: "Carol")
                ],
                sentEventsLock: sentEventsLock
            )

            let linkingService = DeviceLinkingService(
                keychain: keychain,
                notificationCenter: notificationCenter
            )
            let offer = try linkingService.createLinkOffer(
                payload: try makeTestIdentityPayload(),
                sourceDeviceName: "Alice Mac",
                sourcePlatform: "macOS"
            )
            #expect(IdentitySyncSheetView.confirmPendingOffer(id: offer.id, linkingService: linkingService))

            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: bridge,
                identityManager: identityManager,
                transport: MockTransport(),
                locationManager: locationManager,
                userDefaults: defaults,
                nostrTransport: nostrTransport,
                panicNetworkLifecycle: .noop
            )
            let conversationModel = PrivateConversationModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                linkingService: linkingService,
                notificationCenter: notificationCenter
            )
            viewModel.registerNostrKeyMapping(bobNostr.publicKeyHex, for: bobStable)
            viewModel.registerNostrKeyMapping(bobNostr.publicKeyHex, for: bobAccount)

            // 1. Per-chat .ephemeral, .hours24, and .days7 suppress self-copy for Bob while keeping Carol (.off) enabled.
            let confirmedCount = OSAllocatedUnfairLock(initialState: 0)
            for timer in [DisappearingTimer.ephemeral, .hours24, .days7] {
                viewModel.setDisappearingTimer(timer, for: bobStable)
                #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(bobStable) == false)
                #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(bobShort) == false)
                #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(bobAccount) == false)
                #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(carolStable) == true)

                sentEventsLock.withLock { $0.removeAll() }
                let targetCount = confirmedCount.withLock { $0 + 1 }
                nostrTransport.sendPrivateMessageConfirmed("secret-\(timer.rawValue)", to: bobStable, messageID: "msg-\(timer.rawValue)", timestamp: nil) { accepted, _ in
                    if accepted { confirmedCount.withLock { $0 += 1 } }
                }
                let bobSent = await TestHelpers.waitUntil(
                    { confirmedCount.withLock { $0 == targetCount } && sentEventsLock.withLock { $0.count == 1 } },
                    timeout: TestConstants.settleTimeout
                )
                try #require(bobSent)
                #expect(sentEventsLock.withLock { $0.count == 1 })
            }

            // Sending to Carol still emits the recipient event + self-copy.
            sentEventsLock.withLock { $0.removeAll() }
            let carolTargetCount = confirmedCount.withLock { $0 + 1 }
            nostrTransport.sendPrivateMessageConfirmed("carol sync", to: carolStable, messageID: "msg-carol-1", timestamp: nil) { accepted, _ in
                if accepted { confirmedCount.withLock { $0 += 1 } }
            }
            let carolSent = await TestHelpers.waitUntil(
                { confirmedCount.withLock { $0 == carolTargetCount } && sentEventsLock.withLock { $0.count == 2 } },
                timeout: TestConstants.settleTimeout
            )
            try #require(carolSent)

            // 2. Setting timer on 16-hex short ID suppresses 64-hex stable peer and nostr_ account alias;
            //    setting timer on nostr_ account alias suppresses 64-hex stable peer and 16-hex short ID.
            viewModel.setDisappearingTimer(.off, for: bobStable)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(bobStable) == true)

            viewModel.setDisappearingTimer(.hours24, for: bobShort)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(bobStable) == false)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(bobAccount) == false)

            viewModel.setDisappearingTimer(.off, for: bobShort)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(bobStable) == true)

            viewModel.setDisappearingTimer(.days7, for: bobAccount)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(bobStable) == false)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(bobShort) == false)

            // 3. Location-bound GeoDM returns false for self-copies and does not suppress non-location chats.
            let geoAccount = PeerID(nostr_: carolNostr.publicKeyHex)
            viewModel.registerGeoDMGeohash("u4pru", for: geoAccount)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(geoAccount) == false)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(carolStable) == true)

            // 4. Locked/unavailable EncryptedHistoryStore fails closed (never leaks disappearing chat before timers load).
            let lockedURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("linking-locked-\(UUID().uuidString)", isDirectory: true)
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
            #expect(lockedStore.isLoadUnavailable)

            let lockedVM = ChatViewModel(
                keychain: keychain,
                idBridge: bridge,
                identityManager: identityManager,
                transport: MockTransport(),
                locationManager: locationManager,
                userDefaults: defaults,
                encryptedHistoryStore: lockedStore,
                panicNetworkLifecycle: .noop
            )
            let lockedModel = PrivateConversationModel(
                chatViewModel: lockedVM,
                conversations: lockedVM.conversations,
                linkingService: linkingService,
                notificationCenter: notificationCenter
            )
            let lockedTransport = try #require(lockedVM.messageRouter.nostrTransport)
            #expect(lockedTransport.shouldPublishMultiDeviceSelfCopies?(carolStable) == false)

            _ = conversationModel
            _ = lockedModel
        }
    }

    @Test("IdentitySyncSheetView uses high-contrast accentForeground and disables autocorrect/autocapitalization on token fields")
    func identitySyncSheetMatrixContrastAndInputHygiene() throws {
        let matrixDark = ThemePalette.matrix(.dark)
        // Matrix Dark renders black foreground on green accent instead of hardcoded white.
        #expect(matrixDark.accentForeground != .white)

        let sheetURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AuditFixes
            .deletingLastPathComponent() // bitchatTests
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("bitchat/Views/IdentitySyncSheetView.swift")
        let source = try String(contentsOf: sheetURL, encoding: .utf8)

        #expect(!source.contains(".foregroundColor(.white)"))
        #expect(!source.contains(".tint(.white)"))

        let autocorrectCount = source.components(separatedBy: ".autocorrectionDisabled(true)").count - 1
        let autocapCount = source.components(separatedBy: ".textInputAutocapitalization(.never)").count - 1
        #expect(autocorrectCount >= 5)
        #expect(autocapCount >= 5)
    }

    // MARK: - 3. Codex #5a: Autonomous CrewRadarStore Expiry Scrubbing While Sheet Closed

    @Test("CrewRadarStore autonomously purges expired pin coordinates from RAM when CrewRadarSheetView is closed")
    func crewRadarStoreAutonomouslyPurgesExpiredPinsWhileSheetClosed() async throws {
        let start = Date(timeIntervalSince1970: 1_800_500_000)
        let clockLock = OSAllocatedUnfairLock(initialState: start)
        let gate = DeterministicSleepGate()

        let store = CrewRadarStore(
            now: { clockLock.withLock { $0 } },
            sleepForInterval: { interval in
                await gate.sleep(requestedInterval: interval)
            }
        )

        let groupID = Data(repeating: 0x7A, count: 16)
        let beacon = CrewLocationBeacon(
            latitude: 37.7749,
            longitude: -122.4194,
            accuracyMeters: 12,
            ttlSeconds: 60
        )

        // Record pin with 60s GPS TTL + 1800s Check-In TTL while NO CrewRadarSheetView exists.
        store.recordTelemetry(
            groupID: groupID,
            memberFingerprint: "fp-scout",
            nickname: "Scout",
            location: beacon,
            checkIn: CrewCheckInPayload(status: .safe, batteryPercent: 88),
            timestamp: start
        )
        #expect(store.pinsByGroupID[groupID]?["fp-scout"]?.location == beacon)

        // Wait for CrewRadarStore's autonomous timer task to register its first sleep (60s GPS deadline).
        let armedFirst = await TestHelpers.waitUntil(
            { gate.pendingSleepCount == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(armedFirst)
        #expect(gate.lastRequestedInterval == 60)

        // Advance clock to t + 60s and wake the autonomous timer: GPS coordinates MUST be
        // scrubbed from `pinsByGroupID` in RAM immediately while check-in stays until 1800s!
        clockLock.withLock { $0 = start.addingTimeInterval(60) }
        gate.resumeNext()

        let armedSecond = await TestHelpers.waitUntil(
            {
                store.pinsByGroupID[groupID]?["fp-scout"]?.location == nil
                    && gate.pendingSleepCount == 1
            },
            timeout: TestConstants.settleTimeout
        )
        #expect(armedSecond)
        #expect(store.pinsByGroupID[groupID]?["fp-scout"]?.location == nil)
        #expect(store.pinsByGroupID[groupID]?["fp-scout"]?.locationExpiresAt == nil)
        #expect(store.pinsByGroupID[groupID]?["fp-scout"]?.checkIn?.status == .safe)
        #expect(gate.lastRequestedInterval == 1740)

        // Advance clock to t + 1800s and wake the autonomous timer: entire group pin map
        // must be scrubbed from RAM automatically!
        clockLock.withLock { $0 = start.addingTimeInterval(1800) }
        gate.resumeNext()

        let fullyScrubbed = await TestHelpers.waitUntil(
            { store.pinsByGroupID[groupID] == nil },
            timeout: TestConstants.settleTimeout
        )
        #expect(fullyScrubbed)
        #expect(store.pinsByGroupID.isEmpty)

        // Verify `resetForPanic()` cancels any active deadline task and wipes coordinates immediately.
        store.recordTelemetry(
            groupID: groupID,
            memberFingerprint: "fp-scout",
            nickname: "Scout",
            location: beacon,
            checkIn: nil,
            timestamp: start.addingTimeInterval(1800)
        )
        let armedAfterReAdd = await TestHelpers.waitUntil(
            { gate.pendingSleepCount == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(armedAfterReAdd)
        store.resetForPanic()
        #expect(store.pinsByGroupID.isEmpty)
        gate.resumeAll()
    }
}

// MARK: - Thread-Safe Sleep Gate & Isolated Pipeline Context

private final class DeterministicSleepGate: Sendable {
    private struct State {
        var continuations: [CheckedContinuation<Void, Never>] = []
        var lastInterval: TimeInterval?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var pendingSleepCount: Int {
        state.withLock { $0.continuations.count }
    }

    var lastRequestedInterval: TimeInterval? {
        state.withLock { $0.lastInterval }
    }

    func sleep(requestedInterval: TimeInterval) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                state.withLock { s in
                    s.lastInterval = requestedInterval
                    s.continuations.append(continuation)
                }
            }
        } onCancel: {
            resumeAll()
        }
    }

    func resumeNext() {
        let next: CheckedContinuation<Void, Never>? = state.withLock { s in
            guard !s.continuations.isEmpty else { return nil }
            return s.continuations.removeFirst()
        }
        next?.resume()
    }

    func resumeAll() {
        let all: [CheckedContinuation<Void, Never>] = state.withLock { s in
            let copy = s.continuations
            s.continuations.removeAll()
            return copy
        }
        for c in all {
            c.resume()
        }
    }
}

@MainActor
private final class IsolatedSelfCopyPipelineContext: NostrInboundPipelineContext, GeoPresenceContext {
    let currentGeohash: String? = nil
    let activeChannel: ChannelID = .mesh
    var lastGeoNotificationAt: [String: Date] = [:]
    let geoNicknames: [String: String] = [:]
    let teleportedGeoCount: Int = 0
    let spamFilter = SpamFilter()

    private let accountIdentity: NostrIdentity?
    private var processedEventIDs: Set<String> = []
    private(set) var receivedSelfCopyIDs: [String] = []

    init(accountIdentity: NostrIdentity?) {
        self.accountIdentity = accountIdentity
    }

    func hasProcessedNostrEvent(_ eventID: String) -> Bool {
        processedEventIDs.contains(eventID)
    }
    func recordProcessedNostrEvent(_ eventID: String) {
        processedEventIDs.insert(eventID)
    }
    func recordProcessedEphemeralNostrEvent(_ eventID: String) {
        processedEventIDs.insert(eventID)
    }
    func deriveNostrIdentity(forGeohash geohash: String) throws -> NostrIdentity {
        guard let accountIdentity else { throw NSError(domain: "test", code: 1) }
        return accountIdentity
    }
    func currentNostrIdentity() -> NostrIdentity? { accountIdentity }
    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool { false }
    func displayNameForNostrPubkey(_ pubkeyHex: String) -> String { "peer" }
    func favoriteNoiseKey(forNostrPubkey nostrPubkey: String) -> Data? { nil }
    func setGeoNickname(_ nickname: String, forPubkey pubkeyHex: String) {}
    func registerNostrKeyMapping(_ pubkey: String, for peerID: PeerID) {}
    @discardableResult
    func recordGeoParticipant(pubkeyHex: String, seenAt: Date) -> Bool { true }
    @discardableResult
    func handlePublicMessage(_ message: BitchatMessage) -> Bool { true }
    func checkForMentions(_ message: BitchatMessage) {}
    func sendHapticFeedback(for message: BitchatMessage) {}
    func parseMentions(from content: String) -> [String] { [] }
    func handlePrivateMessage(
        _ payload: NoisePayload,
        senderPubkey: String,
        convKey: PeerID,
        id: NostrIdentity,
        messageTimestamp: Date
    ) {}
    func handleDelivered(_ payload: NoisePayload, senderPubkey: String, convKey: PeerID) {}
    func handleReadReceipt(_ payload: NoisePayload, senderPubkey: String, convKey: PeerID) {}
    func handleStandardNIP17Message(
        messageID: String,
        content: String,
        senderPubkey: String,
        convKey: PeerID,
        id: NostrIdentity,
        messageTimestamp: Date,
        isSelfCopy: Bool,
        giftWrapID: String?
    ) {
        if isSelfCopy {
            receivedSelfCopyIDs.append(messageID)
        }
    }

    // GeoPresenceContext
    func recordGeoParticipant(pubkeyHex: String, geohash: String, seenAt: Date) {}
    func geoParticipantCount(for geohash: String) -> Int { 0 }
    func markGeoTeleported(_ pubkeyHexLowercased: String) {}
    @discardableResult
    func appendGeohashMessageIfAbsent(_ message: BitchatMessage, toGeohash geohash: String) -> Bool { false }
    func notifyGeohashActivity(geohash: String, bodyPreview: String) {}
}
