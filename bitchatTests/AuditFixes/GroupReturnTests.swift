//
// GroupReturnTests.swift
// bitchatTests
//
// A device that holds a private group keeps to the group's creator, by
// fingerprint and signing key. These tests check that this still holds for a
// group the device left or was removed from and is invited to again, and that
// an invite carries the creator's signing key when the device knows it.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitNostrCore
import CryptoKit
import Foundation
import Testing
@testable import bitchat

@Suite("A private group comes back with the creator it had")
@MainActor
struct GroupReturnTests {

    // MARK: - Doubles

    /// A Noise identity with a real Ed25519 key, so signatures verify.
    private struct Identity {
        let fingerprint: String
        let nickname: String
        private let signingKey = Curve25519.Signing.PrivateKey()

        init(seed: UInt8, nickname: String) {
            fingerprint = Data(repeating: seed, count: 32).hexEncodedString()
            self.nickname = nickname
        }

        /// The fingerprint and nickname of `other` with another signing key.
        init(sameFingerprintAs other: Identity) {
            fingerprint = other.fingerprint
            nickname = other.nickname
        }

        var peerID: PeerID { PeerID(str: String(fingerprint.prefix(16))) }
        var publicSigningKey: Data { signingKey.publicKey.rawRepresentation }
        var member: GroupMember {
            GroupMember(fingerprint: fingerprint, signingKey: publicSigningKey, nickname: nickname)
        }

        func sign(_ data: Data) -> Data? { try? signingKey.signature(for: data) }
    }

    /// One device with the real group store. It has a Noise session with
    /// everyone in `authenticatedPeers`.
    @MainActor
    private final class Device: ChatGroupContext {
        let identity: Identity
        let groupStore: GroupStore
        var nickname: String { identity.nickname }
        var myPeerID: PeerID { identity.peerID }
        var selectedPrivateChatPeer: PeerID?
        var isAppActive = true
        var isStealthMode = false
        var authenticatedPeers: [PeerID: String] = [:]
        /// Signing keys this device knows from the peers themselves.
        var verifiedSigningKeys: [String: Data] = [:]

        init(identity: Identity, groupStore: GroupStore) {
            self.identity = identity
            self.groupStore = groupStore
        }

        func myNoiseFingerprint() -> String { identity.fingerprint }
        func mySigningPublicKey() -> Data { identity.publicSigningKey }
        func signWithNoiseKey(_ data: Data) -> Data? { identity.sign(data) }

        func getPeerIDForNickname(_ nickname: String) -> PeerID? { nil }
        func isPeerConnected(_ peerID: PeerID) -> Bool { false }
        func peerNickname(for peerID: PeerID) -> String? { nil }
        func meshFingerprint(for peerID: PeerID) -> String? { authenticatedPeers[peerID] }
        func cryptoIdentity(for peerID: PeerID) -> (fingerprint: String, signingKey: Data)? { nil }
        func knownSigningKey(forFingerprint fingerprint: String) -> Data? { verifiedSigningKeys[fingerprint] }
        func connectedPeerID(forFingerprint fingerprint: String) -> PeerID? { nil }
        func isFingerprintBlocked(_ fingerprint: String) -> Bool { false }
        func isNostrDMRelayConnected() -> Bool { false }

        func sendGroupInvitePayload(_ payload: Data, to peerID: PeerID) {}
        func sendGroupKeyUpdatePayload(_ payload: Data, to peerID: PeerID) {}
        func broadcastGroupMessagePayload(_ payload: Data) {}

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
    }

    /// Where a store keeps its data, so that a test can open it again as the
    /// app does after a restart.
    @MainActor
    private final class StoreOnDisk {
        let keychain = MockKeychain()
        let fileURL: URL
        private let suiteName = "group-return-tests-\(UUID().uuidString)"
        private let defaults: UserDefaults

        init() throws {
            defaults = try #require(UserDefaults(suiteName: suiteName))
            defaults.removePersistentDomain(forName: suiteName)
            fileURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(suiteName, isDirectory: true)
                .appendingPathComponent("groups.json")
        }

        func open() -> GroupStore {
            GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: NotificationCenter())
        }

        func remove() {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }
    }

    // MARK: - Fixtures

    private let creator: Identity
    /// The creator's fingerprint with a signing key that is not the creator's.
    private let otherCreatorEntry: Identity
    private let admin = Identity(seed: 0xA2, nickname: "admin")
    private let stranger = Identity(seed: 0xD4, nickname: "stranger")
    private let me = Identity(seed: 0x0E, nickname: "me")

    private let groupID = Data((0..<16).map { UInt8($0) })
    private let joinedEpoch: UInt32 = 3
    private let groupKey = Data(repeating: 0x42, count: BitchatGroup.keyLength)

    init() {
        let creator = Identity(seed: 0xC1, nickname: "creator")
        self.creator = creator
        otherCreatorEntry = Identity(sameFingerprintAs: creator)
    }

    /// An encoded state of the group with `creatorEntry` as its creator and
    /// `admins` as its other admins.
    private func state(
        of groupID: Data? = nil,
        epoch: UInt32,
        creatorEntry: Identity,
        admins: [Identity],
        includesMe: Bool = true,
        signedBy signer: Identity
    ) throws -> Data {
        let members = [creatorEntry] + admins + (includesMe ? [me] : [])
        let group = BitchatGroup(
            groupID: groupID ?? self.groupID,
            name: "trail crew",
            epoch: epoch,
            members: members.map(\.member),
            creatorFingerprint: creatorEntry.fingerprint,
            adminFingerprints: [creatorEntry.fingerprint] + admins.map(\.fingerprint)
        )
        let payload = try #require(GroupStatePayload.makeSigned(
            group: group,
            key: groupKey,
            signerFingerprint: signer.fingerprint,
            sign: signer.sign
        ))
        return try #require(payload.encode())
    }

    private func makeDevice(groupStore: GroupStore? = nil) -> (Device, ChatGroupCoordinator) {
        let device = Device(
            identity: me,
            groupStore: groupStore ?? GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        )
        for peer in [creator, admin, stranger] {
            device.authenticatedPeers[peer.peerID] = peer.fingerprint
        }
        return (device, ChatGroupCoordinator(context: device))
    }

    /// A device that joined through the creator's own invite.
    private func makeJoinedDevice(groupStore: GroupStore? = nil) throws -> (Device, ChatGroupCoordinator) {
        let (device, coordinator) = makeDevice(groupStore: groupStore)
        coordinator.handleGroupInvitePayload(from: creator.peerID, payload: try state(
            epoch: joinedEpoch, creatorEntry: creator, admins: [admin], signedBy: creator
        ))
        try #require(creatorKey(on: device) == creator.publicSigningKey)
        return (device, coordinator)
    }

    enum Departure: CaseIterable, Sendable { case removedByAnAdmin, removedByTheCreator, left }

    /// Ends the membership. The record of it holds through the returned epoch.
    @discardableResult
    private func depart(
        _ departure: Departure,
        _ device: Device,
        _ coordinator: ChatGroupCoordinator,
        from epoch: UInt32? = nil
    ) throws -> UInt32 {
        var recordedEpoch = epoch ?? joinedEpoch
        switch departure {
        case .removedByAnAdmin, .removedByTheCreator:
            recordedEpoch += 1
            let remover = departure == .removedByAnAdmin ? admin : creator
            coordinator.handleGroupKeyUpdatePayload(from: remover.peerID, payload: try state(
                epoch: recordedEpoch, creatorEntry: creator, admins: [admin], includesMe: false, signedBy: remover
            ))
        case .left:
            _ = coordinator.leaveGroup(peerID: PeerID(groupID: groupID))
        }
        try #require(device.groupStore.group(withID: groupID) == nil)
        return recordedEpoch
    }

    /// The signing key stored for the group's creator, or nil without a group.
    private func creatorKey(on device: Device) -> Data? {
        device.groupStore.group(withID: groupID)?.creator?.signingKey
    }

    // MARK: - The creator of a group that comes back

    @Test("An invite back into the group has to name the creator the group had", arguments: Departure.allCases)
    func inviteBackKeepsTheCreator(departure: Departure) throws {
        let (device, coordinator) = try makeJoinedDevice()
        let recordedEpoch = try depart(departure, device, coordinator)

        for inviter in [admin, stranger] {
            coordinator.handleGroupInvitePayload(from: inviter.peerID, payload: try state(
                epoch: recordedEpoch + 1, creatorEntry: otherCreatorEntry, admins: [inviter], signedBy: inviter
            ))
            #expect(device.groupStore.group(withID: groupID) == nil, "\(inviter.nickname)")
        }

        // With the creator it had, the same admin brings the group back, and
        // the creator's next state counts.
        coordinator.handleGroupInvitePayload(from: admin.peerID, payload: try state(
            epoch: recordedEpoch + 1, creatorEntry: creator, admins: [admin], signedBy: admin
        ))
        #expect(creatorKey(on: device) == creator.publicSigningKey)
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try state(
            epoch: recordedEpoch + 2, creatorEntry: creator, admins: [], signedBy: creator
        ))
        #expect(device.groupStore.group(withID: groupID)?.isAdmin(fingerprint: admin.fingerprint) == false)
    }

    @Test("A peer that names itself as the creator cannot take over the ID of a group I was in", arguments: Departure.allCases)
    func anotherPeerCannotBecomeTheCreator(departure: Departure) throws {
        let (device, coordinator) = try makeJoinedDevice()
        let recordedEpoch = try depart(departure, device, coordinator)
        // The device knows the peer's own signing key, and it is the real one.
        device.verifiedSigningKeys[stranger.fingerprint] = stranger.publicSigningKey

        for epoch in [1, recordedEpoch, recordedEpoch + 1] {
            coordinator.handleGroupInvitePayload(from: stranger.peerID, payload: try state(
                epoch: epoch, creatorEntry: stranger, admins: [], signedBy: stranger
            ))
            #expect(device.groupStore.group(withID: groupID) == nil, "epoch \(epoch)")
        }

        // The group's creator can still bring it back.
        coordinator.handleGroupInvitePayload(from: creator.peerID, payload: try state(
            epoch: recordedEpoch + 1, creatorEntry: creator, admins: [admin], signedBy: creator
        ))
        #expect(creatorKey(on: device) == creator.publicSigningKey)
    }

    @Test("The creator is still on record after a restart, and a panic wipe removes the record")
    func recordOutlastsARestart() throws {
        let disk = try StoreOnDisk()
        defer { disk.remove() }
        let recordedEpoch: UInt32
        do {
            let (device, coordinator) = try makeJoinedDevice(groupStore: disk.open())
            recordedEpoch = try depart(.removedByAnAdmin, device, coordinator)
        }
        AppSupportFileStore.drainPendingWrites()
        let otherInvite = try state(
            epoch: recordedEpoch + 1, creatorEntry: otherCreatorEntry, admins: [admin], signedBy: admin
        )

        let (device, coordinator) = makeDevice(groupStore: disk.open())
        coordinator.handleGroupInvitePayload(from: admin.peerID, payload: otherInvite)
        #expect(device.groupStore.group(withID: groupID) == nil)

        device.groupStore.wipe()
        #expect(!FileManager.default.fileExists(atPath: disk.fileURL.path))
        #expect(!disk.open().isRemoved(groupID: groupID, throughEpoch: recordedEpoch))
    }

    @Test("A record from an earlier version, which has no creator, still loads and holds for its epoch")
    func recordFromAnEarlierVersionStillHolds() throws {
        let disk = try StoreOnDisk()
        defer { disk.remove() }
        struct StoredRemoval: Encodable {
            let groupID: Data
            let epoch: UInt32
        }
        struct StoredGroups: Encodable {
            let version = 1
            let removedMemberships: [StoredRemoval]
            let groups: [BitchatGroup] = []
        }
        let storeKey = SymmetricKey(size: .bits256)
        #expect(disk.keychain.saveIdentityKey(storeKey.withUnsafeBytes { Data($0) }, forKey: "groupStoreEncryptionKey"))
        let magic = Data("BCGS1\0".utf8)
        try FileManager.default.createDirectory(at: disk.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try SealedEnvelopeCodec.sealJSON(
            StoredGroups(removedMemberships: [StoredRemoval(groupID: groupID, epoch: joinedEpoch)]),
            using: storeKey,
            magic: magic,
            aad: magic
        ).write(to: disk.fileURL)

        let (device, coordinator) = makeDevice(groupStore: disk.open())
        try #require(device.groupStore.hasCompleteRosterState)
        // Without a creator on record, the key the device knows still counts.
        device.verifiedSigningKeys[creator.fingerprint] = creator.publicSigningKey
        coordinator.handleGroupInvitePayload(from: admin.peerID, payload: try state(
            epoch: joinedEpoch + 1, creatorEntry: otherCreatorEntry, admins: [admin], signedBy: admin
        ))
        #expect(device.groupStore.group(withID: groupID) == nil)
        for epoch in [joinedEpoch, joinedEpoch + 1] {
            coordinator.handleGroupInvitePayload(from: admin.peerID, payload: try state(
                epoch: epoch, creatorEntry: creator, admins: [admin], signedBy: admin
            ))
            #expect((device.groupStore.group(withID: groupID) != nil) == (epoch > joinedEpoch))
        }
    }

    @Test("The creator entry on record holds for the creator's own invite too, as it does in a stored group")
    func recordHoldsForTheCreatorToo() throws {
        // The device has nothing to compare the stranger's first invite with.
        let (device, coordinator) = makeDevice()
        coordinator.handleGroupInvitePayload(from: stranger.peerID, payload: try state(
            epoch: joinedEpoch, creatorEntry: otherCreatorEntry, admins: [stranger], signedBy: stranger
        ))
        try #require(creatorKey(on: device) == otherCreatorEntry.publicSigningKey)

        let creatorsInvite = try state(
            epoch: joinedEpoch + 1, creatorEntry: creator, admins: [admin], signedBy: creator
        )
        coordinator.handleGroupInvitePayload(from: creator.peerID, payload: creatorsInvite)
        #expect(creatorKey(on: device) == otherCreatorEntry.publicSigningKey)

        _ = coordinator.leaveGroup(peerID: PeerID(groupID: groupID))
        coordinator.handleGroupInvitePayload(from: creator.peerID, payload: creatorsInvite)
        #expect(device.groupStore.group(withID: groupID) == nil)
    }

    // MARK: - The creator's signing key, when the device knows it

    @Test("A first invite has to carry the signing key the device knows for the creator")
    func firstInviteCarriesTheKnownKey() throws {
        let (device, coordinator) = makeDevice()
        device.verifiedSigningKeys[creator.fingerprint] = creator.publicSigningKey

        coordinator.handleGroupInvitePayload(from: stranger.peerID, payload: try state(
            epoch: 1, creatorEntry: otherCreatorEntry, admins: [stranger], signedBy: stranger
        ))
        #expect(device.groupStore.groups.isEmpty)

        coordinator.handleGroupInvitePayload(from: admin.peerID, payload: try state(
            epoch: 1, creatorEntry: creator, admins: [admin], signedBy: admin
        ))
        #expect(creatorKey(on: device) == creator.publicSigningKey)
    }

    @Test("The creator's own invite counts even when the device learned another key for it")
    func creatorsOwnInviteOutranksALearnedKey() throws {
        let (device, coordinator) = makeDevice()
        device.verifiedSigningKeys[creator.fingerprint] = otherCreatorEntry.publicSigningKey

        coordinator.handleGroupInvitePayload(from: creator.peerID, payload: try state(
            epoch: 1, creatorEntry: creator, admins: [admin], signedBy: creator
        ))
        #expect(creatorKey(on: device) == creator.publicSigningKey)
    }

    @Test("A group that the creator invited me to comes back with that creator entry, whatever key the device learned", arguments: Departure.allCases)
    func learnedKeyDoesNotOutrankTheCreatorsOwnInvite(departure: Departure) throws {
        let disk = try StoreOnDisk()
        defer { disk.remove() }
        func makeDeviceWithALearnedKey() -> (Device, ChatGroupCoordinator) {
            let (device, coordinator) = makeDevice(groupStore: disk.open())
            device.verifiedSigningKeys[creator.fingerprint] = otherCreatorEntry.publicSigningKey
            return (device, coordinator)
        }
        var (device, coordinator) = makeDeviceWithALearnedKey()
        coordinator.handleGroupInvitePayload(from: creator.peerID, payload: try state(
            epoch: joinedEpoch, creatorEntry: creator, admins: [admin], signedBy: creator
        ))
        try #require(creatorKey(on: device) == creator.publicSigningKey)

        // It holds the second time too, when the admin's invite was the last
        // one, and after a restart with and without the group.
        var epoch = joinedEpoch
        for round in 1...2 {
            AppSupportFileStore.drainPendingWrites()
            (device, coordinator) = makeDeviceWithALearnedKey()
            try #require(creatorKey(on: device) == creator.publicSigningKey, "round \(round)")
            epoch = try depart(departure, device, coordinator, from: epoch)
            AppSupportFileStore.drainPendingWrites()
            (device, coordinator) = makeDeviceWithALearnedKey()

            coordinator.handleGroupInvitePayload(from: admin.peerID, payload: try state(
                epoch: epoch + 1, creatorEntry: otherCreatorEntry, admins: [admin], signedBy: admin
            ))
            #expect(device.groupStore.group(withID: groupID) == nil, "round \(round)")

            epoch += 1
            coordinator.handleGroupInvitePayload(from: admin.peerID, payload: try state(
                epoch: epoch, creatorEntry: creator, admins: [admin], signedBy: admin
            ))
            #expect(creatorKey(on: device) == creator.publicSigningKey, "round \(round)")
        }
    }

    // MARK: - The epoch of a group that comes back

    @Test("An invite back cannot skip further ahead than a state of a stored group, whoever sends it")
    func inviteBackStaysWithinTheEpochStep() throws {
        let furthest = joinedEpoch + 1 + BitchatGroup.maxEpochStep
        for inviter in [admin, creator] {
            for epoch in [furthest, furthest + 1, BitchatGroup.maxEpoch] {
                let (device, coordinator) = try makeJoinedDevice()
                try depart(.removedByAnAdmin, device, coordinator)
                coordinator.handleGroupInvitePayload(from: inviter.peerID, payload: try state(
                    epoch: epoch, creatorEntry: creator, admins: [admin], signedBy: inviter
                ))
                let isBack = device.groupStore.group(withID: groupID) != nil
                #expect(isBack == (epoch == furthest), "\(inviter.nickname) at \(epoch)")
            }
        }
    }

    // MARK: - How long the record lasts

    enum Protection: CaseIterable, Sendable { case used, left, usedBeforeItCameBack }

    @Test("Groups the user neither used nor left do not push out the record of one the user did", arguments: Protection.allCases)
    func otherGroupsDoNotPushOutTheRecord(protection: Protection) throws {
        let (device, coordinator) = try makeJoinedDevice()
        var recordedEpoch: UInt32
        switch protection {
        case .left:
            recordedEpoch = try depart(.left, device, coordinator)
        case .used, .usedBeforeItCameBack:
            device.groupStore.markLocallyParticipated(groupID: groupID)
            recordedEpoch = try depart(.removedByAnAdmin, device, coordinator)
        }
        if protection == .usedBeforeItCameBack {
            coordinator.handleGroupInvitePayload(from: admin.peerID, payload: try state(
                epoch: recordedEpoch + 1, creatorEntry: creator, admins: [admin], signedBy: admin
            ))
            try #require(device.groupStore.group(withID: groupID) != nil)
            recordedEpoch = try depart(.removedByAnAdmin, device, coordinator, from: recordedEpoch + 1)
        }

        // One more than the number of records a device keeps.
        for index in 0...(BitchatGroup.maxGroups * 2) {
            let otherID = Data(repeating: 0xEE, count: 14) + Data([UInt8(index >> 8), UInt8(index & 0xFF)])
            for includesMe in [true, false] {
                coordinator.handleGroupInvitePayload(from: admin.peerID, payload: try state(
                    of: otherID, epoch: includesMe ? 1 : 2, creatorEntry: admin, admins: [],
                    includesMe: includesMe, signedBy: admin
                ))
            }
        }
        #expect(device.groupStore.groups.isEmpty)
        #expect(device.groupStore.isRemoved(groupID: groupID, throughEpoch: recordedEpoch))
    }
}
