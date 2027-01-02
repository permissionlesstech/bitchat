//
// GroupKeyDeliveryDestinationTests.swift
// bitchatTests
//
// A group admin sends each new group key to the other members, over Nostr
// when a member is out of range. These tests check where that key goes: only
// to a Nostr key the sending device maps to the member itself, or to one the
// member proved. Any admin writes the roster, so the Nostr key in another
// member's roster entry routes sealed group messages and nothing more.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation
import Testing
@testable import bitchat

@Suite("The group key goes only to a Nostr key that belongs to the member")
@MainActor
struct GroupKeyDeliveryDestinationTests {

    // MARK: - Doubles

    /// A Noise identity with a real Ed25519 key, so signatures verify.
    private struct Identity {
        let fingerprint: String
        let nickname: String
        let signingKey = Curve25519.Signing.PrivateKey()

        init(seed: UInt8, nickname: String) {
            fingerprint = Data(repeating: seed, count: 32).hexEncodedString()
            self.nickname = nickname
        }

        var peerID: PeerID { PeerID(str: String(fingerprint.prefix(16))) }

        var member: GroupMember {
            GroupMember(fingerprint: fingerprint, signingKey: signingKey.publicKey.rawRepresentation, nickname: nickname)
        }

        func sign(_ data: Data) -> Data? { try? signingKey.signature(for: data) }
    }

    /// The device of a group admin with a connected relay and nobody in
    /// Bluetooth range, so every key it hands out travels over Nostr.
    @MainActor
    private final class Device: ChatGroupContext {
        let identity: Identity
        let groupStore = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        var nickname: String { identity.nickname }
        var myPeerID: PeerID { identity.peerID }
        var selectedPrivateChatPeer: PeerID?
        var isAppActive = true
        var isStealthMode = false

        /// The fingerprint each Noise session authenticated.
        var authenticatedPeers: [PeerID: String] = [:]
        /// The Nostr key that sent a payload arriving from each relay peer.
        var nostrSenders: [PeerID: String] = [:]
        /// Nostr keys this device maps to a member itself, as from a favorite.
        var ownNostrMappings: [String: String] = [:]
        /// Signing keys this device verified itself, from each peer's announce.
        var verifiedSigningKeys: [String: Data] = [:]

        private(set) var nostrStateSends: [(payload: Data, pubkeyHex: String)] = []
        private(set) var nostrMessageSends: [(payload: Data, pubkeyHex: String)] = []

        init(identity: Identity) {
            self.identity = identity
        }

        func myNoiseFingerprint() -> String { identity.fingerprint }
        func mySigningPublicKey() -> Data { identity.member.signingKey }
        func signWithNoiseKey(_ data: Data) -> Data? { identity.sign(data) }

        func getPeerIDForNickname(_ nickname: String) -> PeerID? { nil }
        func isPeerConnected(_ peerID: PeerID) -> Bool { false }
        func peerNickname(for peerID: PeerID) -> String? { nil }
        func meshFingerprint(for peerID: PeerID) -> String? { authenticatedPeers[peerID] }
        func senderNostrPubkeyHex(for peerID: PeerID) -> String? { nostrSenders[peerID] }
        func cryptoIdentity(for peerID: PeerID) -> (fingerprint: String, signingKey: Data)? { nil }
        func connectedPeerID(forFingerprint fingerprint: String) -> PeerID? { nil }
        func nostrPubkeyHex(forFingerprint fingerprint: String) -> String? { ownNostrMappings[fingerprint] }
        func knownSigningKey(forFingerprint fingerprint: String) -> Data? { verifiedSigningKeys[fingerprint] }
        func isFingerprintBlocked(_ fingerprint: String) -> Bool { false }
        func isNostrBlocked(pubkeyHexLowercased: String) -> Bool { false }
        func isNostrDMRelayConnected() -> Bool { true }

        func sendGroupInvitePayload(_ payload: Data, to peerID: PeerID) {}
        func sendGroupKeyUpdatePayload(_ payload: Data, to peerID: PeerID) {}
        func broadcastGroupMessagePayload(_ payload: Data) {}
        /// Like the app's transport: the device's own mapping for the member,
        /// else the Nostr key in the entry it was handed.
        func sendGroupStateViaNostrConfirmed(
            _ payload: Data,
            kind: GroupStore.PendingKeyDelivery.Kind,
            to member: GroupMember,
            completion: @escaping @MainActor @Sendable (Bool) -> Void
        ) {
            guard let pubkeyHex = resolvedNostrPubkeyHex(for: member) else {
                completion(false)
                return
            }
            nostrStateSends.append((payload, pubkeyHex))
            completion(true)
        }
        func sendGroupKeyUpdateViaNostr(_ payload: Data, toPubkeyHex pubkeyHex: String) {
            nostrStateSends.append((payload, pubkeyHex))
        }
        func sendGroupMessageViaNostr(_ payload: Data, toPubkeyHex pubkeyHex: String) {
            nostrMessageSends.append((payload, pubkeyHex))
        }

        @discardableResult
        func appendPrivateMessage(_ message: BitchatMessage, to peerID: PeerID) -> Bool { true }
        func markPrivateChatUnread(_ peerID: PeerID) {}
        func cancelOutgoingMediaSends(forPeerID peerID: PeerID) {}
        func removePrivateChat(_ peerID: PeerID) {}
        func startPrivateChat(with peerID: PeerID) { selectedPrivateChatPeer = peerID }
        func endPrivateChat() { selectedPrivateChatPeer = nil }
        func addSystemMessage(_ content: String) {}
        func addLocalPrivateSystemMessage(_ content: String, to peerID: PeerID) {}
        func notifyPrivateMessage(from senderName: String, message: String, peerID: PeerID) {}

        /// The Nostr keys that were sent a group state carrying `key`.
        func recipients(ofGroupKey key: Data) -> [String] {
            nostrStateSends
                .filter { GroupStatePayload.decode($0.payload)?.key == key }
                .map(\.pubkeyHex)
        }
    }

    // MARK: - Fixtures

    /// The creator, whose device these tests run on.
    private let me = Identity(seed: 0xC1, nickname: "me")
    /// The co-admin that the creator later removes.
    private let coAdmin = Identity(seed: 0xA2, nickname: "co-admin")
    /// The member whose key delivery the co-admin tries to take over.
    private let member = Identity(seed: 0xB3, nickname: "member")

    private let groupID = Data((0..<16).map { UInt8($0) })
    private let createdEpoch: UInt32 = 5
    private let createdKey = Data(repeating: 0x42, count: 32)
    /// The key of the state the co-admin signs one epoch later.
    private let coAdminKey = Data(repeating: 0x66, count: 32)
    /// A Nostr key that only the co-admin holds.
    private let coAdminNostrHex = String(repeating: "ad", count: 32)

    private var groupPeerID: PeerID { PeerID(groupID: groupID) }

    /// My device with the group it created: me, a co-admin and a member, and
    /// a Noise session with the co-admin.
    private func makeCreatorDevice() -> (Device, ChatGroupCoordinator) {
        let device = Device(identity: me)
        device.authenticatedPeers[coAdmin.peerID] = coAdmin.fingerprint
        let group = BitchatGroup(
            groupID: groupID,
            name: "trail crew",
            epoch: createdEpoch,
            members: [me.member, coAdmin.member, member.member],
            creatorFingerprint: me.fingerprint,
            adminFingerprints: [me.fingerprint, coAdmin.fingerprint]
        )
        #expect(device.groupStore.upsert(group, key: createdKey))
        device.groupStore.markLocallyParticipated(groupID: groupID)
        return (device, ChatGroupCoordinator(context: device))
    }

    /// A state the co-admin signs one epoch on, with `memberEntry` as the
    /// member's roster entry. My device applies it.
    private func applyCoAdminState(
        memberEntry: GroupMember,
        on coordinator: ChatGroupCoordinator
    ) throws {
        let group = BitchatGroup(
            groupID: groupID,
            name: "trail crew",
            epoch: createdEpoch + 1,
            members: [me.member, coAdmin.member, memberEntry],
            creatorFingerprint: me.fingerprint,
            adminFingerprints: [me.fingerprint, coAdmin.fingerprint]
        )
        let payload = try #require(GroupStatePayload.makeSigned(
            group: group,
            key: coAdminKey,
            signerFingerprint: coAdmin.fingerprint,
            sign: coAdmin.sign
        )?.encode())
        coordinator.handleGroupKeyUpdatePayload(from: coAdmin.peerID, payload: payload)
    }

    /// The member's entry with a Nostr key that the co-admin holds.
    private var memberEntryWithCoAdminNostrKey: GroupMember {
        var entry = member.member
        entry.nostrPubkeyHex = coAdminNostrHex
        return entry
    }

    /// I remove the co-admin, which makes a new group key. Returns that key.
    private func removeCoAdmin(on device: Device, with coordinator: ChatGroupCoordinator) throws -> Data {
        if case .error(let message) = coordinator.removeMember(fingerprint: coAdmin.fingerprint, from: groupPeerID) {
            Issue.record("Removing the co-admin failed: \(message)")
        }
        let group = try #require(device.groupStore.group(withID: groupID))
        #expect(!group.isMember(fingerprint: coAdmin.fingerprint))
        let key = try #require(device.groupStore.key(forGroupID: groupID))
        #expect(key != coAdminKey)
        return key
    }

    /// A group message at the co-admin's epoch that carries a signed proof
    /// that `signingKey` and `nostrIdentity` belong together.
    private func messageWithNostrProof(
        signingKey: Curve25519.Signing.PrivateKey,
        nostrIdentity: NostrIdentity
    ) throws -> Data {
        let publicKey = signingKey.publicKey.rawRepresentation
        let sign: (Data) -> Data? = { try? signingKey.signature(for: $0) }
        let proof = try #require(GroupCrypto.makeSignedNostrBinding(
            senderSigningKey: publicKey,
            nostrIdentity: nostrIdentity,
            signWithEd25519: sign
        ))
        return try GroupCrypto.sealMessage(
            content: "on my way",
            messageID: UUID().uuidString,
            senderNickname: member.nickname,
            senderSigningKey: publicKey,
            senderNostrBinding: proof,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
            groupID: groupID,
            epoch: createdEpoch + 1,
            key: coAdminKey,
            sign: sign
        )
    }

    // MARK: - A Nostr key written by another admin

    @Test("A Nostr key that a co-admin wrote into a member's entry is not sent the next group key")
    func coAdminWrittenNostrKeyGetsNoGroupKey() throws {
        let (device, coordinator) = makeCreatorDevice()
        try applyCoAdminState(memberEntry: memberEntryWithCoAdminNostrKey, on: coordinator)
        #expect(device.groupStore.group(withID: groupID)?.epoch == createdEpoch + 1)

        let newKey = try removeCoAdmin(on: device, with: coordinator)

        #expect(!device.recipients(ofGroupKey: newKey).contains(coAdminNostrHex))
        // The key is still owed to the member, for a route that is theirs.
        #expect(device.groupStore.pendingKeyDelivery(groupID: groupID, memberFingerprint: member.fingerprint) != nil)
    }

    @Test("A key request sent from that Nostr key is not answered with the group key")
    func keyRequestFromCoAdminWrittenNostrKeyGetsNoGroupKey() throws {
        let (device, coordinator) = makeCreatorDevice()
        try applyCoAdminState(memberEntry: memberEntryWithCoAdminNostrKey, on: coordinator)
        let newKey = try removeCoAdmin(on: device, with: coordinator)
        let epoch = try #require(device.groupStore.group(withID: groupID)?.epoch)

        // A request the member really signed, sent on from the co-admin's key.
        let request = try #require(GroupKeySyncRequestPayload.makeSigned(
            groupID: groupID,
            currentEpoch: epoch - 1,
            observedEpoch: epoch,
            requesterFingerprint: member.fingerprint,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
            sign: member.sign
        )?.encode())
        let relayPeer = PeerID(nostr_: coAdminNostrHex)
        device.nostrSenders[relayPeer] = coAdminNostrHex
        let sendsBeforeTheRequest = device.nostrStateSends.count
        coordinator.handleGroupKeyUpdatePayload(from: relayPeer, payload: request)

        let answers = device.nostrStateSends.dropFirst(sendsBeforeTheRequest)
        #expect(!answers.contains { $0.pubkeyHex == coAdminNostrHex && GroupStatePayload.decode($0.payload)?.key == newKey })
    }

    @Test("A proof made with a signing key that a co-admin wrote into the entry does not count")
    func proofUnderCoAdminWrittenSigningKeyGetsNoGroupKey() throws {
        let (device, coordinator) = makeCreatorDevice()
        // I know the member's signing key myself, from their own announce.
        device.verifiedSigningKeys[member.fingerprint] = member.member.signingKey

        // The co-admin swaps the signing key in the member's entry for its
        // own, then proves a Nostr key of its own with that signing key.
        let coAdminSecondKey = Curve25519.Signing.PrivateKey()
        let coAdminNostr = try NostrIdentity.generate()
        let rewritten = GroupMember(
            fingerprint: member.fingerprint,
            signingKey: coAdminSecondKey.publicKey.rawRepresentation,
            nickname: member.nickname
        )
        try applyCoAdminState(memberEntry: rewritten, on: coordinator)
        coordinator.handleGroupMessagePayload(
            try messageWithNostrProof(signingKey: coAdminSecondKey, nostrIdentity: coAdminNostr),
            timestamp: Date()
        )

        let newKey = try removeCoAdmin(on: device, with: coordinator)

        #expect(!device.recipients(ofGroupKey: newKey).contains(coAdminNostr.publicKeyHex.lowercased()))
        #expect(device.recipients(ofGroupKey: newKey).isEmpty)
    }

    // MARK: - A Nostr key that belongs to the member

    @Test("A Nostr key the member proved with the signing key I know is sent the group key")
    func memberProvenNostrKeyGetsTheGroupKey() throws {
        let (device, coordinator) = makeCreatorDevice()
        device.verifiedSigningKeys[member.fingerprint] = member.member.signingKey
        try applyCoAdminState(memberEntry: member.member, on: coordinator)
        let memberNostr = try NostrIdentity.generate()
        coordinator.handleGroupMessagePayload(
            try messageWithNostrProof(signingKey: member.signingKey, nostrIdentity: memberNostr),
            timestamp: Date()
        )
        // A co-admin's later claim for the same entry changes nothing.
        try applyCoAdminState(memberEntry: memberEntryWithCoAdminNostrKey, on: coordinator)

        let newKey = try removeCoAdmin(on: device, with: coordinator)

        #expect(device.recipients(ofGroupKey: newKey) == [memberNostr.publicKeyHex.lowercased()])
    }

    @Test("A proof counts only with a signing key I know for the member myself")
    func proofUnderASigningKeyIDoNotKnowGetsNoGroupKey() throws {
        let (device, coordinator) = makeCreatorDevice()
        // Another admin invited the member, and I never saw their announce:
        // the signing key in the roster is all I have, and an admin wrote it.
        try applyCoAdminState(memberEntry: member.member, on: coordinator)
        let memberNostr = try NostrIdentity.generate()
        coordinator.handleGroupMessagePayload(
            try messageWithNostrProof(signingKey: member.signingKey, nostrIdentity: memberNostr),
            timestamp: Date()
        )

        let newKey = try removeCoAdmin(on: device, with: coordinator)

        #expect(device.recipients(ofGroupKey: newKey).isEmpty)
        #expect(device.groupStore.pendingKeyDelivery(groupID: groupID, memberFingerprint: member.fingerprint) != nil)
    }

    @Test("My own mapping for a member is sent the group key, whatever the roster says")
    func ownMappingGetsTheGroupKey() throws {
        let (device, coordinator) = makeCreatorDevice()
        let memberNostrHex = String(repeating: "b3", count: 32)
        device.ownNostrMappings[member.fingerprint] = memberNostrHex
        try applyCoAdminState(memberEntry: memberEntryWithCoAdminNostrKey, on: coordinator)

        let newKey = try removeCoAdmin(on: device, with: coordinator)

        #expect(device.recipients(ofGroupKey: newKey) == [memberNostrHex])
    }

    // MARK: - The app's identity store

    @Test("The app counts a proof only against the signing key in its own identity store")
    func appChecksAProofAgainstItsIdentityStore() throws {
        let suiteName = "group-key-delivery-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keychain = MockKeychain()
        let identityManager = SecureIdentityStateManager(keychain)
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            identityManager: identityManager,
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            panicNetworkLifecycle: .noop
        )

        // The app saw the member's announce, so its identity store holds the
        // member's signing key under the member's Noise fingerprint.
        let noiseKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let fingerprint = noiseKey.sha256Fingerprint()
        let signingKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        identityManager.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: noiseKey,
            signingPublicKey: signingKey,
            claimedNickname: member.nickname
        )
        #expect(viewModel.knownSigningKey(forFingerprint: fingerprint) == signingKey)
        #expect(viewModel.knownSigningKey(forFingerprint: coAdmin.fingerprint) == nil)

        func provenKey(forEntryWithSigningKey entrySigningKey: Data, nostrKey: String) -> String? {
            let entry = GroupMember(fingerprint: fingerprint, signingKey: entrySigningKey, nickname: member.nickname)
            let caseGroupID = Data((0..<BitchatGroup.groupIDLength).map { _ in UInt8.random(in: 0...255) })
            let group = BitchatGroup(
                groupID: caseGroupID,
                name: "trail crew",
                epoch: createdEpoch,
                members: [me.member, entry],
                creatorFingerprint: me.fingerprint
            )
            #expect(viewModel.groupStore.upsert(group, key: createdKey))
            defer { viewModel.groupStore.removeGroup(withID: caseGroupID) }
            viewModel.groupStore.recordVerifiedMemberNostrPubkey(
                groupID: caseGroupID,
                memberFingerprint: fingerprint,
                signingKey: entrySigningKey,
                nostrPubkeyHex: nostrKey
            )
            #expect(viewModel.groupStore.verifiedMemberNostrPubkeyHex(inGroup: caseGroupID, member: entry) == nostrKey)
            return viewModel.keyDeliveryNostrPubkeyHex(for: entry, inGroup: caseGroupID)
        }

        let memberNostrKey = String(repeating: "b3", count: 32)
        #expect(provenKey(forEntryWithSigningKey: signingKey, nostrKey: memberNostrKey) == memberNostrKey)
        // The same entry with another signing key, and a proof made with it.
        let otherSigningKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        #expect(provenKey(forEntryWithSigningKey: otherSigningKey, nostrKey: coAdminNostrHex) == nil)
    }

    @Test("A roster Nostr key without proof still routes sealed group messages")
    func rosterNostrKeyStillRoutesSealedMessages() throws {
        let (device, coordinator) = makeCreatorDevice()
        try applyCoAdminState(memberEntry: memberEntryWithCoAdminNostrKey, on: coordinator)

        coordinator.sendGroupMessage("see you at the hut", to: groupPeerID)

        // Members who are not each other's favorites reach each other this
        // way. The message is sealed with the group key, so the route alone
        // opens nothing.
        #expect(device.nostrMessageSends.map(\.pubkeyHex) == [coAdminNostrHex])
        #expect(device.nostrStateSends.isEmpty)
    }
}
