//
// GroupRemovedAdminStateTests.swift
// bitchatTests
//
// A group's creator can take the admin role away. These tests check that the
// creator's state then outranks the states that admin signs, whatever order
// they arrive in and whatever epoch or key the admin picks, and that states
// from admins in good standing are still ordered as before.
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

@Suite("A creator's removal of a group admin outranks that admin's own states")
@MainActor
struct GroupRemovedAdminStateTests {

    // MARK: - Doubles

    /// A Noise identity with a real Ed25519 key, so state signatures verify.
    private struct Identity {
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

        func sign(_ data: Data) -> Data? { try? signingKey.signature(for: data) }
    }

    /// One device: its identity, its group store, and the peers whose Noise
    /// sessions it has authenticated.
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
        /// The Nostr key that sent a payload arriving from each relay peer.
        var nostrSenders: [PeerID: String] = [:]
        private(set) var systemMessages: [String] = []

        init(identity: Identity, groupStore: GroupStore = GroupStore(keychain: MockKeychain(), persistsToDisk: false)) {
            self.identity = identity
            self.groupStore = groupStore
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
        func addSystemMessage(_ content: String) { systemMessages.append(content) }
        func addLocalPrivateSystemMessage(_ content: String, to peerID: PeerID) {}
        func notifyPrivateMessage(from senderName: String, message: String, peerID: PeerID) {}
    }

    // MARK: - Fixtures

    private let creator = Identity(seed: 0xC1, nickname: "creator")
    /// The co-admin the creator removes or demotes.
    private let formerAdmin = Identity(seed: 0xA2, nickname: "former admin")
    /// A co-admin the creator keeps.
    private let coAdmin = Identity(seed: 0xB3, nickname: "co-admin")
    private let me = Identity(seed: 0x0E, nickname: "me")
    private let newcomer = Identity(seed: 0xD4, nickname: "newcomer")

    private let groupID = Data((0..<16).map { UInt8($0) })
    private let joinedEpoch: UInt32 = 3
    private let joinedKey = Data(repeating: 0x42, count: 32)
    /// The largest and smallest possible keys: the raw-key order between two
    /// states at one epoch always favours `smallestKey`.
    private let creatorKey = Data(repeating: 0xFF, count: 32)
    private let smallestKey = Data(count: 32)
    private let formerAdminKey = Data(repeating: 0x0A, count: 32)

    private var everyone: [Identity] { [creator, formerAdmin, coAdmin, me] }

    /// An encoded group state signed by `signer`. `creatorNostrKey` is the
    /// Nostr key the state names in the creator's roster entry.
    private func state(
        epoch: UInt32,
        key: Data,
        members: [Identity],
        admins: [Identity],
        creatorNostrKey: String? = nil,
        signedBy signer: Identity
    ) throws -> Data {
        let group = BitchatGroup(
            groupID: groupID,
            name: "trail crew",
            epoch: epoch,
            members: members.map { identity in
                var entry = identity.member
                if identity.fingerprint == creator.fingerprint {
                    entry.nostrPubkeyHex = creatorNostrKey
                }
                return entry
            },
            creatorFingerprint: creator.fingerprint,
            adminFingerprints: admins.map(\.fingerprint)
        )
        let payload = try #require(GroupStatePayload.makeSigned(
            group: group,
            key: key,
            signerFingerprint: signer.fingerprint,
            sign: signer.sign
        ))
        return try #require(payload.encode())
    }

    /// The creator's state that takes `formerAdmin` out of the group.
    private func removal(epoch: UInt32) throws -> Data {
        try state(epoch: epoch, key: creatorKey, members: [creator, coAdmin, me], admins: [creator, coAdmin], signedBy: creator)
    }

    /// A state `formerAdmin` signs that keeps itself as an admin.
    private func formerAdminState(epoch: UInt32, key: Data) throws -> Data {
        try state(epoch: epoch, key: key, members: everyone, admins: [creator, formerAdmin, coAdmin], signedBy: formerAdmin)
    }

    /// A device that joined through the creator's invite, unless its store
    /// already holds the group or `sendsInvite` is false, and that has Noise
    /// sessions with everyone.
    private func makeJoinedDevice(
        as identity: Identity? = nil,
        groupStore: GroupStore? = nil,
        sendsInvite: Bool = true
    ) throws -> (Device, ChatGroupCoordinator) {
        let device = groupStore.map { Device(identity: identity ?? me, groupStore: $0) } ?? Device(identity: identity ?? me)
        for peer in [creator, formerAdmin, coAdmin, newcomer] {
            device.authenticatedPeers[peer.peerID] = peer.fingerprint
        }
        let coordinator = ChatGroupCoordinator(context: device)
        if sendsInvite, device.groupStore.group(withID: groupID) == nil {
            let invite = try state(
                epoch: joinedEpoch,
                key: joinedKey,
                members: everyone,
                admins: [creator, formerAdmin, coAdmin],
                signedBy: creator
            )
            coordinator.handleGroupInvitePayload(from: creator.peerID, payload: invite)
            #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch)
        }
        return (device, coordinator)
    }

    private func expectCreatorsState(on device: Device, epoch: UInt32, sourceLocation: SourceLocation = #_sourceLocation) {
        let group = device.groupStore.group(withID: groupID)
        #expect(group?.epoch == epoch, sourceLocation: sourceLocation)
        #expect(device.groupStore.key(forGroupID: groupID) == creatorKey, sourceLocation: sourceLocation)
        #expect(group?.isAdmin(fingerprint: formerAdmin.fingerprint) == false, sourceLocation: sourceLocation)
    }

    // MARK: - The removed admin's own states

    struct Race: Sendable, CustomTestStringConvertible {
        /// How far above the joined epoch the former admin signs. The
        /// creator's removal is always one above the joined epoch.
        let formerAdminAhead: UInt32
        let removalArrivesFirst: Bool

        var testDescription: String {
            "former admin +\(formerAdminAhead), \(removalArrivesFirst ? "removal first" : "removal last")"
        }

        static let all: [Race] = [1, 2, BitchatGroup.maxEpochStep].flatMap { ahead in
            [Race(formerAdminAhead: ahead, removalArrivesFirst: false), Race(formerAdminAhead: ahead, removalArrivesFirst: true)]
        }
    }

    @Test("The creator's removal wins in either order, at any epoch, against any key", arguments: Race.all)
    func removalOutranksTheRemovedAdminsState(race: Race) throws {
        let (device, coordinator) = try makeJoinedDevice()
        let removalEpoch = joinedEpoch + 1
        // At the removal's own epoch the former admin picks the smallest key.
        let forkKey = race.formerAdminAhead == 1 ? smallestKey : formerAdminKey
        let fork = try formerAdminState(epoch: joinedEpoch + race.formerAdminAhead, key: forkKey)
        let removal = try removal(epoch: removalEpoch)

        if race.removalArrivesFirst {
            coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: removal)
            coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: fork)
        } else {
            coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: fork)
            // While only the former admin has spoken, its state is the group's.
            #expect(device.groupStore.key(forGroupID: groupID) == forkKey)
            coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: removal)
        }

        expectCreatorsState(on: device, epoch: removalEpoch)
        #expect(device.groupStore.group(withID: groupID)?.isMember(fingerprint: formerAdmin.fingerprint) == false)

        // However far ahead the former admin jumps next, nothing changes.
        for ahead in [1, 2, BitchatGroup.maxEpochStep] {
            let jump = try formerAdminState(epoch: removalEpoch + ahead, key: smallestKey)
            coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: jump)
            coordinator.handleGroupInvitePayload(from: formerAdmin.peerID, payload: jump)
        }
        expectCreatorsState(on: device, epoch: removalEpoch)
        #expect(device.groupStore.group(withID: groupID)?.isMember(fingerprint: formerAdmin.fingerprint) == false)
    }

    @Test("A demoted admin who stays a member cannot keep the group on its own state")
    func demotionOutranksTheDemotedAdminsState() throws {
        let (device, coordinator) = try makeJoinedDevice()
        coordinator.handleGroupKeyUpdatePayload(
            from: formerAdmin.peerID,
            payload: try formerAdminState(epoch: joinedEpoch + 500, key: formerAdminKey)
        )
        let demotion = try state(
            epoch: joinedEpoch + 1,
            key: creatorKey,
            members: everyone,
            admins: [creator, coAdmin],
            signedBy: creator
        )
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: demotion)

        expectCreatorsState(on: device, epoch: joinedEpoch + 1)
        #expect(device.groupStore.group(withID: groupID)?.isMember(fingerprint: formerAdmin.fingerprint) == true)

        coordinator.handleGroupKeyUpdatePayload(
            from: formerAdmin.peerID,
            payload: try formerAdminState(epoch: joinedEpoch + 900, key: smallestKey)
        )
        expectCreatorsState(on: device, epoch: joinedEpoch + 1)
    }

    @Test("A state from an admin that only the removed admin named gives way too")
    func removalOutranksAnAdminNamedOnlyByTheRemovedAdmin() throws {
        let (device, coordinator) = try makeJoinedDevice()
        // The former admin adds a newcomer as an admin and steps down, so the
        // state the device ends on is neither signed by it nor names it.
        let handover = try state(
            epoch: joinedEpoch + 100,
            key: formerAdminKey,
            members: everyone + [newcomer],
            admins: [creator, coAdmin, newcomer],
            signedBy: formerAdmin
        )
        let newcomerKey = Data(repeating: 0x0D, count: 32)
        let followUp = try state(
            epoch: joinedEpoch + 101,
            key: newcomerKey,
            members: [creator, coAdmin, me, newcomer],
            admins: [creator, coAdmin, newcomer],
            signedBy: newcomer
        )
        coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: handover)
        coordinator.handleGroupKeyUpdatePayload(from: newcomer.peerID, payload: followUp)
        #expect(device.groupStore.key(forGroupID: groupID) == newcomerKey)

        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(epoch: joinedEpoch + 1))

        expectCreatorsState(on: device, epoch: joinedEpoch + 1)
        #expect(device.groupStore.group(withID: groupID)?.isMember(fingerprint: newcomer.fingerprint) == false)
    }

    @Test("The removed admin's state gives way when another admin sent it on again")
    func removalOutranksTheRemovedAdminsStateSentAgainByAnotherAdmin() throws {
        let (device, coordinator) = try makeJoinedDevice()
        // The co-admin holds the former admin's state and repeats it, as
        // admins do on every new session: same epoch, same key, own signature.
        let fork = try formerAdminState(epoch: joinedEpoch + 1, key: smallestKey)
        let repeated = try state(
            epoch: joinedEpoch + 1,
            key: smallestKey,
            members: everyone,
            admins: [creator, formerAdmin, coAdmin],
            signedBy: coAdmin
        )
        coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: fork)
        coordinator.handleGroupKeyUpdatePayload(from: coAdmin.peerID, payload: repeated)
        #expect(device.groupStore.key(forGroupID: groupID) == smallestKey)

        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(epoch: joinedEpoch + 1))

        expectCreatorsState(on: device, epoch: joinedEpoch + 1)
    }

    @Test("Many states from the removed admin do not push its first one out of reach")
    func removalOutranksALongRunOfTheRemovedAdminsStates() throws {
        let (device, coordinator) = try makeJoinedDevice()
        // More states than a device remembers signers for.
        let count: UInt32 = 70
        for ahead in 1...count {
            coordinator.handleGroupKeyUpdatePayload(
                from: formerAdmin.peerID,
                payload: try formerAdminState(epoch: joinedEpoch + ahead, key: formerAdminKey)
            )
        }
        #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch + count)

        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(epoch: joinedEpoch + 1))

        expectCreatorsState(on: device, epoch: joinedEpoch + 1)
    }

    // MARK: - Every order of arrival

    private struct Delivery {
        let sender: Identity
        let payload: Data
    }

    private func deliver(_ deliveries: [Delivery], to coordinator: ChatGroupCoordinator) {
        for delivery in deliveries {
            coordinator.handleGroupKeyUpdatePayload(from: delivery.sender.peerID, payload: delivery.payload)
        }
    }

    private func everyOrder(of deliveries: [Delivery]) -> [[Delivery]] {
        guard deliveries.count > 1 else { return [deliveries] }
        return deliveries.indices.flatMap { index -> [[Delivery]] in
            var others = deliveries
            let first = others.remove(at: index)
            return everyOrder(of: others).map { [first] + $0 }
        }
    }

    @Test("A co-admin's change after the removal wins over the removed admin's state of the same epoch, in every order")
    func removedAdminsLosingStateDoesNotCount() throws {
        let coAdminKey = Data(repeating: 0x05, count: 32)
        let deliveries = [
            Delivery(sender: creator, payload: try removal(epoch: joinedEpoch + 1)),
            Delivery(sender: formerAdmin, payload: try formerAdminState(epoch: joinedEpoch + 2, key: formerAdminKey)),
            Delivery(sender: coAdmin, payload: try state(
                epoch: joinedEpoch + 2,
                key: coAdminKey,
                members: [creator, coAdmin, me],
                admins: [creator, coAdmin],
                signedBy: coAdmin
            ))
        ]
        for order in everyOrder(of: deliveries) {
            let (device, coordinator) = try makeJoinedDevice()
            deliver(order, to: coordinator)

            let group = device.groupStore.group(withID: groupID)
            let names = order.map(\.sender.nickname).joined(separator: ", ")
            #expect(group?.epoch == joinedEpoch + 2, "\(names)")
            #expect(device.groupStore.key(forGroupID: groupID) == coAdminKey, "\(names)")
            #expect(group?.isAdmin(fingerprint: formerAdmin.fingerprint) == false, "\(names)")
        }
    }

    @Test(
        "A later state from a co-admin the creator kept stands, whether the removed admin's state arrived before it or not, in every order",
        arguments: [false, true]
    )
    func coAdminsLaterStateStandsWhateverArrivedBeforeIt(stillNamesTheFormerAdmin: Bool) throws {
        // The co-admin signs above the former admin's state. Either it has
        // applied the removal, or it has not heard of it and still names the
        // former admin. Nothing in a state says which state it replaced.
        let coAdminKey = Data(repeating: 0x05, count: 32)
        let deliveries = [
            Delivery(sender: creator, payload: try removal(epoch: joinedEpoch + 1)),
            Delivery(sender: formerAdmin, payload: try formerAdminState(epoch: joinedEpoch + 2, key: formerAdminKey)),
            Delivery(sender: coAdmin, payload: try state(
                epoch: joinedEpoch + 3,
                key: coAdminKey,
                members: stillNamesTheFormerAdmin ? everyone : [creator, coAdmin, me],
                admins: stillNamesTheFormerAdmin ? [creator, formerAdmin, coAdmin] : [creator, coAdmin],
                signedBy: coAdmin
            ))
        ]
        for order in everyOrder(of: deliveries) {
            let (device, coordinator) = try makeJoinedDevice()
            deliver(order, to: coordinator)

            let group = device.groupStore.group(withID: groupID)
            let names = order.map(\.sender.nickname).joined(separator: ", ")
            #expect(group?.epoch == joinedEpoch + 3, "\(names)")
            #expect(device.groupStore.key(forGroupID: groupID) == coAdminKey, "\(names)")
            #expect(group?.isAdmin(fingerprint: formerAdmin.fingerprint) == stillNamesTheFormerAdmin, "\(names)")
        }
    }

    @Test("Many states from an admin that only the removed admin named do not hide where its role comes from")
    func removalOutranksALongRunFromAnAdminNamedOnlyByTheRemovedAdmin() throws {
        let (device, coordinator) = try makeJoinedDevice()
        coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: try state(
            epoch: joinedEpoch + 2,
            key: formerAdminKey,
            members: everyone + [newcomer],
            admins: [creator, formerAdmin, coAdmin, newcomer],
            signedBy: formerAdmin
        ))
        let lastEpoch = try rotateManyTimes(
            by: newcomer,
            after: joinedEpoch + 2,
            members: everyone + [newcomer],
            on: coordinator
        )
        #expect(device.groupStore.group(withID: groupID)?.epoch == lastEpoch)

        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(epoch: joinedEpoch + 1))

        expectCreatorsState(on: device, epoch: joinedEpoch + 1)
    }

    @Test("A repeat of the removal wins when the removed admin's smaller key replaced a co-admin's state")
    func repeatedRemovalOutranksTheRemovedAdminsSmallerKey() throws {
        let (device, coordinator) = try makeJoinedDevice()
        // The co-admin changes the group before it hears of the removal, so
        // its state still names the former admin.
        let unaware = try state(
            epoch: joinedEpoch + 2,
            key: formerAdminKey,
            members: everyone,
            admins: [creator, formerAdmin, coAdmin],
            signedBy: coAdmin
        )
        let removal = try removal(epoch: joinedEpoch + 1)
        coordinator.handleGroupKeyUpdatePayload(from: coAdmin.peerID, payload: unaware)
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: removal)
        coordinator.handleGroupKeyUpdatePayload(
            from: formerAdmin.peerID,
            payload: try formerAdminState(epoch: joinedEpoch + 2, key: smallestKey)
        )
        #expect(device.groupStore.key(forGroupID: groupID) == smallestKey)

        // The creator sends its state again on every new session.
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: removal)

        expectCreatorsState(on: device, epoch: joinedEpoch + 1)
    }

    @Test("After the creator gives the role back, an old removal no longer counts, in every order")
    func oldRemovalDoesNotUndoTheCreatorsLaterState() throws {
        let laterKey = Data(repeating: 0xEE, count: 32)
        let adminsState = Delivery(
            sender: formerAdmin,
            payload: try formerAdminState(epoch: joinedEpoch + 3, key: formerAdminKey)
        )
        let deliveries = [
            Delivery(sender: creator, payload: try removal(epoch: joinedEpoch + 1)),
            Delivery(sender: creator, payload: try state(
                epoch: joinedEpoch + 2,
                key: laterKey,
                members: everyone,
                admins: [creator, formerAdmin, coAdmin],
                signedBy: creator
            )),
            adminsState
        ]
        for order in everyOrder(of: deliveries) {
            let (device, coordinator) = try makeJoinedDevice()
            deliver(order, to: coordinator)
            // Admins send their state again on every new session.
            deliver([adminsState], to: coordinator)

            #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 3)
            #expect(device.groupStore.key(forGroupID: groupID) == formerAdminKey)

            // A new removal still wins, at the same epoch and with a larger key.
            coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(epoch: joinedEpoch + 3))
            expectCreatorsState(on: device, epoch: joinedEpoch + 3)
        }
    }

    @Test("Many changes by a co-admin the creator kept stand, also when the removed admin's state arrived before them")
    func coAdminsLongRunStandsAfterTheRemovedAdminsState() throws {
        let (device, coordinator) = try makeJoinedDevice()
        coordinator.handleGroupKeyUpdatePayload(
            from: formerAdmin.peerID,
            payload: try formerAdminState(epoch: joinedEpoch + 2, key: formerAdminKey)
        )
        let lastEpoch = try rotateManyTimes(by: coAdmin, after: joinedEpoch + 2, members: everyone, on: coordinator)
        #expect(device.groupStore.group(withID: groupID)?.epoch == lastEpoch)

        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(epoch: joinedEpoch + 1))

        // A device that received only the co-admin's last state holds it too.
        #expect(device.groupStore.group(withID: groupID)?.epoch == lastEpoch)
        #expect(device.groupStore.key(forGroupID: groupID) == Data(repeating: 0x30, count: 32))
    }

    /// Lets `admin` sign more states than a device remembers. Each one names
    /// everyone but `me` as an admin. Returns the epoch of the last one.
    private func rotateManyTimes(
        by admin: Identity,
        after epoch: UInt32,
        members: [Identity],
        on coordinator: ChatGroupCoordinator
    ) throws -> UInt32 {
        let count = UInt32(GroupStore.StateLineage.maxSteps) + 8
        for ahead in 1...count {
            coordinator.handleGroupKeyUpdatePayload(from: admin.peerID, payload: try state(
                epoch: epoch + ahead,
                key: Data(repeating: 0x30, count: 32),
                members: members,
                admins: members.filter { $0.fingerprint != me.fingerprint },
                signedBy: admin
            ))
        }
        return epoch + count
    }

    @Test("After the removal, an admin the creator kept still changes the group")
    func adminInGoodStandingStillRotatesAfterTheRemoval() throws {
        let (device, coordinator) = try makeJoinedDevice()
        coordinator.handleGroupKeyUpdatePayload(
            from: formerAdmin.peerID,
            payload: try formerAdminState(epoch: joinedEpoch + 500, key: formerAdminKey)
        )
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(epoch: joinedEpoch + 1))
        expectCreatorsState(on: device, epoch: joinedEpoch + 1)

        let coAdminKey = Data(repeating: 0x20, count: 32)
        let rotation = try state(
            epoch: joinedEpoch + 2,
            key: coAdminKey,
            members: [creator, coAdmin, me],
            admins: [creator, coAdmin],
            signedBy: coAdmin
        )
        coordinator.handleGroupKeyUpdatePayload(from: coAdmin.peerID, payload: rotation)

        #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 2)
        #expect(device.groupStore.key(forGroupID: groupID) == coAdminKey)
    }

    @Test("My own change as a co-admin the creator kept stands, also when the removed admin's state arrived before it")
    func myOwnChangeStandsAfterTheRemovedAdminsState() throws {
        let (device, coordinator) = try makeJoinedDevice(as: coAdmin)
        coordinator.handleGroupKeyUpdatePayload(
            from: formerAdmin.peerID,
            payload: try formerAdminState(epoch: joinedEpoch + 500, key: formerAdminKey)
        )
        let groupPeerID = PeerID(groupID: groupID)
        #expect(coordinator.promoteCoAdmin(fingerprint: me.fingerprint, in: groupPeerID))
        #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 501)

        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(epoch: joinedEpoch + 1))

        // The members that received my change hold it, whatever arrived
        // before it, so this device holds it too.
        #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 501)
        #expect(device.groupStore.group(withID: groupID)?.isAdmin(fingerprint: me.fingerprint) == true)
    }

    @Test("The removal still wins when the app restarts between the two states")
    func removalOutranksTheRemovedAdminsStateAcrossARestart() throws {
        let keychain = MockKeychain()
        let suiteName = "group-removed-admin-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(suiteName, isDirectory: true)
        let fileURL = directory.appendingPathComponent("groups.json")
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
        func openStore() -> GroupStore {
            GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: NotificationCenter())
        }

        do {
            let (device, coordinator) = try makeJoinedDevice(groupStore: openStore())
            coordinator.handleGroupKeyUpdatePayload(
                from: formerAdmin.peerID,
                payload: try formerAdminState(epoch: joinedEpoch + 500, key: formerAdminKey)
            )
            #expect(device.groupStore.key(forGroupID: groupID) == formerAdminKey)
        }

        // A new store reads what the first one saved.
        let (device, coordinator) = try makeJoinedDevice(groupStore: openStore())
        #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 500)
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(epoch: joinedEpoch + 1))

        expectCreatorsState(on: device, epoch: joinedEpoch + 1)
    }

    @Test("When the creator's state also leaves me out, I leave the group")
    func removalThatAlsoLeavesMeOutEndsMyMembership() throws {
        let (device, coordinator) = try makeJoinedDevice()
        coordinator.handleGroupKeyUpdatePayload(
            from: formerAdmin.peerID,
            payload: try formerAdminState(epoch: joinedEpoch + 500, key: formerAdminKey)
        )
        let withoutUs = try state(
            epoch: joinedEpoch + 1,
            key: creatorKey,
            members: [creator, coAdmin],
            admins: [creator, coAdmin],
            signedBy: creator
        )
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: withoutUs)

        #expect(device.groupStore.group(withID: groupID) == nil)
        #expect(device.groupStore.key(forGroupID: groupID) == nil)
    }

    // MARK: - Over Nostr

    private let creatorNostrKey = String(repeating: "c1", count: 32)
    private let formerAdminNostrKey = String(repeating: "a2", count: 32)

    /// A relay peer whose payloads `nostrKey` sent.
    private func relayPeer(sendingFrom nostrKey: String, on device: Device) -> PeerID {
        let peerID = PeerID(nostr_: nostrKey)
        device.nostrSenders[peerID] = nostrKey
        return peerID
    }

    @Test("The removal arrives over Nostr although the removed admin put its Nostr key in the creator's entry")
    func removalOverNostrOutranksARosterThatRenamesTheCreatorsNostrKey() throws {
        let (device, coordinator) = try makeJoinedDevice()
        // The former admin's state names its own Nostr key for the creator.
        let fork = try state(
            epoch: joinedEpoch + 500,
            key: formerAdminKey,
            members: everyone,
            admins: [creator, formerAdmin, coAdmin],
            creatorNostrKey: formerAdminNostrKey,
            signedBy: formerAdmin
        )
        coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: fork)
        #expect(device.groupStore.group(withID: groupID)?.creator?.nostrPubkeyHex == formerAdminNostrKey)

        // The creator is out of range and sends the removal from its Nostr key.
        let removal = try state(
            epoch: joinedEpoch + 1,
            key: creatorKey,
            members: [creator, coAdmin, me],
            admins: [creator, coAdmin],
            creatorNostrKey: creatorNostrKey,
            signedBy: creator
        )
        coordinator.handleGroupKeyUpdatePayload(
            from: relayPeer(sendingFrom: creatorNostrKey, on: device),
            payload: removal
        )

        expectCreatorsState(on: device, epoch: joinedEpoch + 1)
    }

    @Test("A state the creator signed is not taken from the Nostr key another admin put in the creator's entry")
    func creatorSignedStateFromAnotherNostrKeyIsIgnored() throws {
        let (device, coordinator) = try makeJoinedDevice()
        // While still an admin, the former admin names its own Nostr key for
        // the creator. Later it holds the notice of its own removal: a state
        // the creator signed, with a key that the former admin knows.
        let renaming = try state(
            epoch: joinedEpoch + 1,
            key: formerAdminKey,
            members: everyone,
            admins: [creator, formerAdmin, coAdmin],
            creatorNostrKey: formerAdminNostrKey,
            signedBy: formerAdmin
        )
        coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: renaming)
        let noticeKey = Data(repeating: 0x07, count: 32)
        let notice = try state(
            epoch: joinedEpoch + 2,
            key: noticeKey,
            members: [creator, coAdmin, me],
            admins: [creator, coAdmin],
            creatorNostrKey: creatorNostrKey,
            signedBy: creator
        )

        coordinator.handleGroupKeyUpdatePayload(
            from: relayPeer(sendingFrom: formerAdminNostrKey, on: device),
            payload: notice
        )
        #expect(device.groupStore.key(forGroupID: groupID) == formerAdminKey)

        // The creator's own delivery of its state still goes through.
        let removal = try state(
            epoch: joinedEpoch + 2,
            key: creatorKey,
            members: [creator, coAdmin, me],
            admins: [creator, coAdmin],
            creatorNostrKey: creatorNostrKey,
            signedBy: creator
        )
        coordinator.handleGroupKeyUpdatePayload(
            from: relayPeer(sendingFrom: creatorNostrKey, on: device),
            payload: removal
        )
        expectCreatorsState(on: device, epoch: joinedEpoch + 2)
    }

    /// The state as it reads without the signature that covers the roster's
    /// Nostr keys: readers drop those keys, and the older signature, which
    /// versions that sign no routing send alone, still verifies.
    private func withoutRoutingSignature(_ payload: Data) throws -> Data {
        let routingSignature: UInt8 = 0x0C
        var stripped = Data()
        for field in try #require(GroupTLV.parse(payload)) where field.type != routingSignature {
            try GroupTLV.put(field.type, field.value, into: &stripped)
        }
        return stripped
    }

    @Test(
        "A removal notice without its routing signature replaces nothing when it comes from the Nostr key another admin put in the creator's entry",
        arguments: [1, 500] as [UInt32]
    )
    func noticeWithoutRoutingSignatureDoesNotReplaceTheStoredState(formerAdminAhead: UInt32) throws {
        let (device, coordinator) = try makeJoinedDevice()
        // The former admin's state names its own Nostr key for the creator.
        let forkEpoch = joinedEpoch + formerAdminAhead
        coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: try state(
            epoch: forkEpoch,
            key: formerAdminKey,
            members: everyone,
            admins: [creator, formerAdmin, coAdmin],
            creatorNostrKey: formerAdminNostrKey,
            signedBy: formerAdmin
        ))
        // The notice of its removal: a state the creator signed, with a key
        // that the former admin knows. Without the routing signature it no
        // longer says which Nostr key the creator sends from. Its key is the
        // smaller one, so at the former admin's own epoch the order between
        // two keys would favour it.
        let noticeKey = Data(repeating: 0x07, count: 32)
        let notice = try state(
            epoch: joinedEpoch + 1,
            key: noticeKey,
            members: [creator, coAdmin, me],
            admins: [creator, coAdmin],
            creatorNostrKey: creatorNostrKey,
            signedBy: creator
        )

        coordinator.handleGroupKeyUpdatePayload(
            from: relayPeer(sendingFrom: formerAdminNostrKey, on: device),
            payload: try withoutRoutingSignature(notice)
        )
        #expect(device.groupStore.group(withID: groupID)?.epoch == forkEpoch)
        #expect(device.groupStore.key(forGroupID: groupID) == formerAdminKey)

        // The creator's own delivery of the removal still replaces that state.
        let removal = try state(
            epoch: joinedEpoch + 1,
            key: creatorKey,
            members: [creator, coAdmin, me],
            admins: [creator, coAdmin],
            creatorNostrKey: creatorNostrKey,
            signedBy: creator
        )
        coordinator.handleGroupKeyUpdatePayload(
            from: relayPeer(sendingFrom: creatorNostrKey, on: device),
            payload: removal
        )
        expectCreatorsState(on: device, epoch: joinedEpoch + 1)
    }

    @Test("A creator whose version signs no routing still moves the group forward over Nostr, and takes it back over a Noise session")
    func creatorWithoutRoutingSignatureIsStillHeard() throws {
        // A group as an earlier version stored it: the roster holds a Nostr
        // key for the creator, and no state the creator signed says so.
        let store = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        #expect(store.upsert(
            BitchatGroup(
                groupID: groupID,
                name: "trail crew",
                epoch: joinedEpoch,
                members: everyone.map { identity in
                    var entry = identity.member
                    if identity.fingerprint == creator.fingerprint {
                        entry.nostrPubkeyHex = creatorNostrKey
                    }
                    return entry
                },
                creatorFingerprint: creator.fingerprint,
                adminFingerprints: [creator, formerAdmin, coAdmin].map(\.fingerprint)
            ),
            key: joinedKey
        ))
        let (device, coordinator) = try makeJoinedDevice(groupStore: store)
        let creatorOverNostr = relayPeer(sendingFrom: creatorNostrKey, on: device)

        let rotationKey = Data(repeating: 0x21, count: 32)
        let rotation = try state(
            epoch: joinedEpoch + 1,
            key: rotationKey,
            members: everyone,
            admins: [creator, formerAdmin, coAdmin],
            signedBy: creator
        )
        coordinator.handleGroupKeyUpdatePayload(from: creatorOverNostr, payload: try withoutRoutingSignature(rotation))
        #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 1)
        #expect(device.groupStore.key(forGroupID: groupID) == rotationKey)

        // Against a state the former admin signed far ahead, the same roster
        // entry is not enough: any admin could have written it.
        coordinator.handleGroupKeyUpdatePayload(
            from: formerAdmin.peerID,
            payload: try formerAdminState(epoch: joinedEpoch + 500, key: formerAdminKey)
        )
        let removal = try withoutRoutingSignature(try removal(epoch: joinedEpoch + 2))
        coordinator.handleGroupKeyUpdatePayload(from: creatorOverNostr, payload: removal)
        #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 500)
        #expect(device.groupStore.key(forGroupID: groupID) == formerAdminKey)

        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: removal)
        expectCreatorsState(on: device, epoch: joinedEpoch + 2)
    }

    // MARK: - After a state left me out

    /// Where a store keeps its data, so that a test can open it again as the
    /// app does after a restart.
    @MainActor
    private final class StoreOnDisk {
        let keychain = MockKeychain()
        let fileURL: URL
        private let suiteName = "group-removed-admin-tests-\(UUID().uuidString)"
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

    /// The creator's state that takes `formerAdmin` and this device out.
    private func removalThatLeavesMeOut(epoch: UInt32) throws -> Data {
        try state(epoch: epoch, key: creatorKey, members: [creator, coAdmin], admins: [creator, coAdmin], signedBy: creator)
    }

    /// What the former admin can send after that: its old state, a newer one,
    /// and a state from an admin that only it names.
    private func statesFromTheFormerAdminsSide(oldState: Data) throws -> [Delivery] {
        [
            Delivery(sender: formerAdmin, payload: oldState),
            Delivery(sender: formerAdmin, payload: try formerAdminState(epoch: joinedEpoch + 501, key: smallestKey)),
            Delivery(sender: newcomer, payload: try state(
                epoch: joinedEpoch + 502,
                key: smallestKey,
                members: everyone + [newcomer],
                admins: [creator, formerAdmin, coAdmin, newcomer],
                signedBy: newcomer
            ))
        ]
    }

    private func expectNoGroup(
        on device: Device,
        after deliveries: [Delivery],
        to coordinator: ChatGroupCoordinator,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        for delivery in deliveries {
            coordinator.handleGroupKeyUpdatePayload(from: delivery.sender.peerID, payload: delivery.payload)
            coordinator.handleGroupInvitePayload(from: delivery.sender.peerID, payload: delivery.payload)
            #expect(device.groupStore.group(withID: groupID) == nil, "\(delivery.sender.nickname)", sourceLocation: sourceLocation)
            #expect(device.groupStore.key(forGroupID: groupID) == nil, "\(delivery.sender.nickname)", sourceLocation: sourceLocation)
        }
    }

    @Test(
        "After the creator's state left me out, no state from the admin it removed brings the group back",
        arguments: [true, false]
    )
    func removedAdminCannotBringBackAGroupTheCreatorTookMeOutOf(itsStateArrivedFirst: Bool) throws {
        let (device, coordinator) = try makeJoinedDevice()
        let oldState = try formerAdminState(epoch: joinedEpoch + 500, key: formerAdminKey)
        if itsStateArrivedFirst {
            coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: oldState)
        }
        coordinator.handleGroupKeyUpdatePayload(
            from: creator.peerID,
            payload: try removalThatLeavesMeOut(epoch: joinedEpoch + 1)
        )
        #expect(device.groupStore.group(withID: groupID) == nil)

        expectNoGroup(on: device, after: try statesFromTheFormerAdminsSide(oldState: oldState), to: coordinator)
    }

    @Test(
        "A newer invite from the creator, or from an admin the creator's state names, brings the group back",
        arguments: [true, false]
    )
    func newerInviteFromAnAdminTheCreatorNamesBringsTheGroupBack(fromTheCreator: Bool) throws {
        let (device, coordinator) = try makeJoinedDevice()
        let oldState = try formerAdminState(epoch: joinedEpoch + 500, key: formerAdminKey)
        coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: oldState)
        coordinator.handleGroupKeyUpdatePayload(
            from: creator.peerID,
            payload: try removalThatLeavesMeOut(epoch: joinedEpoch + 1)
        )
        #expect(device.groupStore.group(withID: groupID) == nil)

        // The epoch of the removal itself is still not enough.
        let inviter = fromTheCreator ? creator : coAdmin
        for epoch in [joinedEpoch + 1, joinedEpoch + 2] {
            coordinator.handleGroupInvitePayload(from: inviter.peerID, payload: try state(
                epoch: epoch,
                key: creatorKey,
                members: [creator, coAdmin, me],
                admins: [creator, coAdmin],
                signedBy: inviter
            ))
            #expect((device.groupStore.group(withID: groupID) != nil) == (epoch == joinedEpoch + 2))
        }
        expectCreatorsState(on: device, epoch: joinedEpoch + 2)

        // Back in the group, the former admin's states are refused as before.
        coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: oldState)
        expectCreatorsState(on: device, epoch: joinedEpoch + 2)
    }

    @Test("The removed admin's states stay out after the app restarts, and a panic wipe leaves nothing of the removal")
    func removedAdminCannotBringTheGroupBackAfterARestart() throws {
        let disk = try StoreOnDisk()
        defer { disk.remove() }
        let oldState = try formerAdminState(epoch: joinedEpoch + 500, key: formerAdminKey)

        do {
            let (device, coordinator) = try makeJoinedDevice(groupStore: disk.open())
            coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: oldState)
            coordinator.handleGroupKeyUpdatePayload(
                from: creator.peerID,
                payload: try removalThatLeavesMeOut(epoch: joinedEpoch + 1)
            )
            #expect(device.groupStore.group(withID: groupID) == nil)
        }

        // A new store reads what the first one saved.
        let (device, coordinator) = try makeJoinedDevice(groupStore: disk.open(), sendsInvite: false)
        #expect(device.groupStore.isRemoved(groupID: groupID, throughEpoch: joinedEpoch + 1))
        expectNoGroup(on: device, after: try statesFromTheFormerAdminsSide(oldState: oldState), to: coordinator)

        device.groupStore.wipe()
        #expect(!FileManager.default.fileExists(atPath: disk.fileURL.path))
        #expect(!disk.open().isRemoved(groupID: groupID, throughEpoch: joinedEpoch + 1))
    }

    @Test("A removal that an earlier version stored still loads and still holds for its epoch")
    func removalStoredByAnEarlierVersionStillLoads() throws {
        let disk = try StoreOnDisk()
        defer { disk.remove() }
        // The stored form before removals kept the admins of the removing state.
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
            StoredGroups(removedMemberships: [StoredRemoval(groupID: groupID, epoch: joinedEpoch + 1)]),
            using: storeKey,
            magic: magic,
            aad: magic
        ).write(to: disk.fileURL)

        let (device, coordinator) = try makeJoinedDevice(groupStore: disk.open(), sendsInvite: false)
        #expect(device.groupStore.hasCompleteRosterState)
        #expect(device.groupStore.isRemoved(groupID: groupID, throughEpoch: joinedEpoch + 1))

        // That version kept no admins with the removal, so above its epoch
        // any admin's state brings the group back, as it did then.
        coordinator.handleGroupInvitePayload(
            from: formerAdmin.peerID,
            payload: try formerAdminState(epoch: joinedEpoch + 1, key: formerAdminKey)
        )
        #expect(device.groupStore.group(withID: groupID) == nil)
        coordinator.handleGroupInvitePayload(
            from: formerAdmin.peerID,
            payload: try formerAdminState(epoch: joinedEpoch + 2, key: formerAdminKey)
        )
        #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 2)
    }

    // MARK: - Admins in good standing

    @Test("An older state from the creator does not undo later states from admins it names")
    func lateCreatorStateKeepsLaterStatesFromItsOwnAdmins() throws {
        let (device, coordinator) = try makeJoinedDevice()
        // The co-admin makes the newcomer an admin, and the newcomer then
        // rotates the key. The creator's state from before both arrives last.
        let promotion = try state(
            epoch: joinedEpoch + 2,
            key: Data(repeating: 0x21, count: 32),
            members: everyone + [newcomer],
            admins: [creator, formerAdmin, coAdmin, newcomer],
            signedBy: coAdmin
        )
        let newcomerKey = Data(repeating: 0x0D, count: 32)
        let rotation = try state(
            epoch: joinedEpoch + 3,
            key: newcomerKey,
            members: everyone + [newcomer],
            admins: [creator, formerAdmin, coAdmin, newcomer],
            signedBy: newcomer
        )
        let lateCreatorState = try state(
            epoch: joinedEpoch + 1,
            key: creatorKey,
            members: everyone,
            admins: [creator, formerAdmin, coAdmin],
            signedBy: creator
        )
        coordinator.handleGroupKeyUpdatePayload(from: coAdmin.peerID, payload: promotion)
        coordinator.handleGroupKeyUpdatePayload(from: newcomer.peerID, payload: rotation)
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: lateCreatorState)

        #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 3)
        #expect(device.groupStore.key(forGroupID: groupID) == newcomerKey)
    }

    @Test("Many changes by an admin that a co-admin named do not hide where its role comes from")
    func lateCreatorStateKeepsALongRunFromAPromotedAdmin() throws {
        let (device, coordinator) = try makeJoinedDevice()
        coordinator.handleGroupKeyUpdatePayload(from: coAdmin.peerID, payload: try state(
            epoch: joinedEpoch + 2,
            key: Data(repeating: 0x21, count: 32),
            members: everyone + [newcomer],
            admins: [creator, formerAdmin, coAdmin, newcomer],
            signedBy: coAdmin
        ))
        let lastEpoch = try rotateManyTimes(
            by: newcomer,
            after: joinedEpoch + 2,
            members: everyone + [newcomer],
            on: coordinator
        )
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try state(
            epoch: joinedEpoch + 1,
            key: creatorKey,
            members: everyone,
            admins: [creator, formerAdmin, coAdmin],
            signedBy: creator
        ))

        #expect(device.groupStore.group(withID: groupID)?.epoch == lastEpoch)
        #expect(device.groupStore.group(withID: groupID)?.isAdmin(fingerprint: newcomer.fingerprint) == true)
    }

    @Test("A full record keeps the step before the last one, which another state can still replace")
    func fullRecordKeepsTheStepBeforeTheLast() {
        let first = creator.fingerprint
        let second = coAdmin.fingerprint
        var lineage = GroupStore.StateLineage(floorEpoch: 0)
        func record(epoch: UInt32, signer: String) {
            lineage.record(.init(epoch: epoch, signer: signer, admins: [first, second]))
        }
        // The signers alternate, so only the last two steps have the same one.
        let full = UInt32(GroupStore.StateLineage.maxSteps)
        for epoch in 1...full {
            record(epoch: epoch, signer: epoch.isMultiple(of: 2) ? second : first)
        }
        record(epoch: full + 1, signer: second)
        // The first admin's state of the same epoch wins the key order.
        record(epoch: full + 1, signer: first)

        #expect(lineage.steps.count == GroupStore.StateLineage.maxSteps)
        // The first admin signed the stored state. When the creator's state
        // names only the second one, the step before the last is what gives
        // the first admin the role.
        #expect(lineage.stands(againstCreatorStateAt: full - 1, naming: [second], localSigner: me.fingerprint))
        #expect(lineage.stands(againstCreatorStateAt: full - 1, naming: [first], localSigner: me.fingerprint))
        #expect(!lineage.stands(againstCreatorStateAt: full - 1, naming: [newcomer.fingerprint], localSigner: me.fingerprint))
    }

    @Test("A state the creator signed before I joined never replaces my state")
    func creatorStateFromBeforeMyInviteIsIgnored() throws {
        let (device, coordinator) = try makeJoinedDevice()
        coordinator.handleGroupKeyUpdatePayload(
            from: formerAdmin.peerID,
            payload: try formerAdminState(epoch: joinedEpoch + 5, key: formerAdminKey)
        )
        // From an epoch before the invite, when neither co-admin had the role.
        let earlier = try state(
            epoch: joinedEpoch - 1,
            key: creatorKey,
            members: [creator, formerAdmin, coAdmin],
            admins: [creator],
            signedBy: creator
        )
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: earlier)

        #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 5)
        #expect(device.groupStore.key(forGroupID: groupID) == formerAdminKey)
    }

    @Test("Two admins in good standing at one epoch still settle on the smaller key")
    func sameEpochStatesFromCurrentAdminsKeepTheRawKeyOrder() throws {
        // Deployed iOS and Android builds keep the smaller key, so a fixed
        // build must do the same or a mixed group would split.
        let coAdminKey = Data(repeating: 0x20, count: 32)
        let fromCreator = try state(
            epoch: joinedEpoch + 1,
            key: creatorKey,
            members: everyone,
            admins: [creator, formerAdmin, coAdmin],
            signedBy: creator
        )
        let fromCoAdmin = try state(
            epoch: joinedEpoch + 1,
            key: coAdminKey,
            members: everyone,
            admins: [creator, formerAdmin, coAdmin],
            signedBy: coAdmin
        )
        for creatorFirst in [true, false] {
            let (device, coordinator) = try makeJoinedDevice()
            if creatorFirst {
                coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: fromCreator)
                coordinator.handleGroupKeyUpdatePayload(from: coAdmin.peerID, payload: fromCoAdmin)
            } else {
                coordinator.handleGroupKeyUpdatePayload(from: coAdmin.peerID, payload: fromCoAdmin)
                coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: fromCreator)
            }
            #expect(device.groupStore.key(forGroupID: groupID) == coAdminKey)
        }
    }
}
