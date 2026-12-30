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

        /// This identity as the record of signers names an admin.
        var adminID: String {
            GroupStore.StateLineage.adminID(fingerprint: fingerprint, signingKey: member.signingKey)
        }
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
    /// The raw-key order between two states at one epoch never favours
    /// `creatorKey` and always favours `smallestKey`. The largest possible
    /// key is `GroupStatePayload.removalNoticeKey`, which no group has.
    private let creatorKey = Data(repeating: 0xFE, count: 32)
    private let smallestKey = Data(count: 32)
    private let formerAdminKey = Data(repeating: 0x0A, count: 32)

    private var everyone: [Identity] { [creator, formerAdmin, coAdmin, me] }

    /// An encoded group state signed by `signer`. `creatorNostrKey` is the
    /// Nostr key the state names in the creator's roster entry, and
    /// `signerNostrKey` the one it names in its signer's entry.
    private func state(
        epoch: UInt32,
        key: Data,
        members: [Identity],
        admins: [Identity],
        creatorNostrKey: String? = nil,
        signerNostrKey: String? = nil,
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
                if let signerNostrKey, identity.fingerprint == signer.fingerprint {
                    entry.nostrPubkeyHex = signerNostrKey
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

    /// What a device holds of the group.
    private struct Held: Equatable {
        let epoch: UInt32
        let key: Data?
        let members: Set<String>
        let admins: Set<String>
    }

    private func held(on device: Device) -> Held? {
        device.groupStore.group(withID: groupID).map { group in
            Held(
                epoch: group.epoch,
                key: device.groupStore.key(forGroupID: groupID),
                members: Set(group.members.map(\.fingerprint)),
                admins: Set(group.adminFingerprints)
            )
        }
    }

    /// The creator takes the role from the former admin, the co-admin gives
    /// it back one epoch later, and the former admin then changes the group.
    private func statesAroundAPromotion() throws -> (invite: Delivery, demotion: Delivery, promotion: Delivery, promoted: Delivery) {
        let withTheFormerAdmin = [creator, formerAdmin, coAdmin]
        return (
            invite: Delivery(sender: creator, payload: try state(
                epoch: joinedEpoch,
                key: joinedKey,
                members: everyone,
                admins: withTheFormerAdmin,
                signedBy: creator
            )),
            demotion: Delivery(sender: creator, payload: try state(
                epoch: joinedEpoch + 1,
                key: creatorKey,
                members: everyone,
                admins: [creator, coAdmin],
                signedBy: creator
            )),
            promotion: Delivery(sender: coAdmin, payload: try state(
                epoch: joinedEpoch + 2,
                key: Data(repeating: 0x05, count: 32),
                members: everyone,
                admins: withTheFormerAdmin,
                signedBy: coAdmin
            )),
            promoted: Delivery(sender: formerAdmin, payload: try state(
                epoch: joinedEpoch + 3,
                key: formerAdminKey,
                members: everyone,
                admins: withTheFormerAdmin,
                signedBy: formerAdmin
            ))
        )
    }

    @Test("A promotion that arrives after the promoted admin's state still counts, in every order of arrival")
    func latePromotionCountsInEveryOrder() throws {
        let states = try statesAroundAPromotion()
        let names = [
            states.invite.payload: "invite",
            states.demotion.payload: "demotion",
            states.promotion.payload: "promotion",
            states.promoted.payload: "promoted admin's state"
        ]
        let promotedEpoch = joinedEpoch + 3
        for order in everyOrder(of: [states.invite, states.demotion, states.promotion, states.promoted]) {
            // The first state to arrive is the one the device joins with.
            let (device, coordinator) = try makeJoinedDevice(sendsInvite: false)
            let orderNames = order.compactMap { names[$0.payload] }.joined(separator: ", ")
            // A state from an admin that the stored state does not name yet
            // is refused, and the creator's older state takes back a state
            // whose signer nothing on the device gives the role yet. Both
            // are right at that moment, and the sender sends its state
            // again on every new session. So the states arrive once in
            // this order, and then again.
            var heardThePromotion = false
            var heldBeforeTheLastRound: Held?
            for round in 1...4 {
                if round == 4 {
                    heldBeforeTheLastRound = held(on: device)
                }
                for delivery in order {
                    let before = held(on: device)
                    coordinator.handleGroupKeyUpdatePayload(from: delivery.sender.peerID, payload: delivery.payload)
                    // Once the device has received the promotion, the
                    // creator's older state takes nothing back.
                    if delivery.payload == states.demotion.payload, heardThePromotion, before?.epoch == promotedEpoch {
                        #expect(held(on: device) == before, "round \(round) of \(orderNames)")
                    }
                    if delivery.payload == states.promotion.payload {
                        heardThePromotion = true
                    }
                }
            }

            let end = held(on: device)
            #expect(end == heldBeforeTheLastRound, "\(orderNames)")
            #expect(end?.epoch == promotedEpoch, "\(orderNames)")
            #expect(end?.key == formerAdminKey, "\(orderNames)")
            #expect(end?.admins == Set([creator, coAdmin, formerAdmin].map(\.fingerprint)), "\(orderNames)")
        }
    }

    @Test("A late promotion still counts after the app restarts, and a panic wipe leaves nothing of it")
    func latePromotionStillCountsAfterARestart() throws {
        let disk = try StoreOnDisk()
        defer { disk.remove() }
        let states = try statesAroundAPromotion()
        do {
            let (device, coordinator) = try makeJoinedDevice(groupStore: disk.open())
            deliver([states.promoted, states.promotion], to: coordinator)
            #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 3)
        }

        // A new store reads what the first one saved.
        let (device, coordinator) = try makeJoinedDevice(groupStore: disk.open(), sendsInvite: false)
        deliver([states.demotion], to: coordinator)
        #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 3)
        #expect(device.groupStore.key(forGroupID: groupID) == formerAdminKey)

        device.groupStore.wipe()
        #expect(!FileManager.default.fileExists(atPath: disk.fileURL.path))
        #expect(disk.open().stateLineage(forGroupID: groupID) == nil)
    }

    @Test("A late state from the removed admin gives no one the role")
    func lateStateFromTheRemovedAdminGivesNoOneTheRole() throws {
        let (device, coordinator) = try makeJoinedDevice()
        let withTheNewcomer = [creator, formerAdmin, coAdmin, newcomer]
        // The former admin names the newcomer far ahead, and the newcomer
        // signs the state the device ends on.
        coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: try state(
            epoch: joinedEpoch + 9,
            key: formerAdminKey,
            members: everyone + [newcomer],
            admins: withTheNewcomer,
            signedBy: formerAdmin
        ))
        let newcomerKey = Data(repeating: 0x0D, count: 32)
        coordinator.handleGroupKeyUpdatePayload(from: newcomer.peerID, payload: try state(
            epoch: joinedEpoch + 10,
            key: newcomerKey,
            members: everyone + [newcomer],
            admins: withTheNewcomer,
            signedBy: newcomer
        ))
        #expect(device.groupStore.key(forGroupID: groupID) == newcomerKey)
        // Then the former admin sends states of earlier epochs that name
        // the newcomer too.
        for epoch in [joinedEpoch + 2, joinedEpoch + 5] {
            coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: try state(
                epoch: epoch,
                key: smallestKey,
                members: everyone + [newcomer],
                admins: withTheNewcomer,
                signedBy: formerAdmin
            ))
        }
        #expect(device.groupStore.key(forGroupID: groupID) == newcomerKey)

        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(epoch: joinedEpoch + 1))

        expectCreatorsState(on: device, epoch: joinedEpoch + 1)
    }

    @Test("A co-admin's late copy of a state that the device took from the removed admin adds nothing")
    func coAdminsLateCopyOfTheRemovedAdminsStateAddsNothing() throws {
        let (device, coordinator) = try makeJoinedDevice()
        let laterKey = Data(repeating: 0x0B, count: 32)
        coordinator.handleGroupKeyUpdatePayload(
            from: formerAdmin.peerID,
            payload: try formerAdminState(epoch: joinedEpoch + 2, key: formerAdminKey)
        )
        coordinator.handleGroupKeyUpdatePayload(
            from: formerAdmin.peerID,
            payload: try formerAdminState(epoch: joinedEpoch + 3, key: laterKey)
        )
        // The co-admin still holds the first of the two and sends it on, as
        // admins do on every new session: same epoch, same key, own
        // signature. The device applied that state from the former admin.
        coordinator.handleGroupKeyUpdatePayload(from: coAdmin.peerID, payload: try state(
            epoch: joinedEpoch + 2,
            key: formerAdminKey,
            members: everyone,
            admins: [creator, formerAdmin, coAdmin],
            signedBy: coAdmin
        ))
        #expect(device.groupStore.key(forGroupID: groupID) == laterKey)

        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(epoch: joinedEpoch + 1))

        expectCreatorsState(on: device, epoch: joinedEpoch + 1)
    }

    @Test(
        "A co-admin's copy of a state that the device saw from the removed admin adds nothing, also when another state holds that epoch",
        arguments: [
            ["first", "second", "copy", "later"],
            ["first", "second", "later", "copy"],
            ["second", "first", "copy", "later"],
            ["second", "later", "first", "copy"],
            ["first", "copy", "second", "later"]
        ]
    )
    func coAdminsCopyOfAStateSeenFromTheRemovedAdminAddsNothing(order: [String]) throws {
        let laterKey = Data(repeating: 0x0B, count: 32)
        // The former admin signs one epoch twice, the second time with
        // the smaller key and one more admin, and then the next epoch.
        // The co-admin holds the first of these states and sends it on
        // under its own signature.
        let deliveries = [
            "first": Delivery(sender: formerAdmin, payload: try formerAdminState(epoch: joinedEpoch + 2, key: formerAdminKey)),
            "second": Delivery(sender: formerAdmin, payload: try state(
                epoch: joinedEpoch + 2,
                key: smallestKey,
                members: everyone + [newcomer],
                admins: [creator, formerAdmin, coAdmin, newcomer],
                signedBy: formerAdmin
            )),
            "copy": Delivery(sender: coAdmin, payload: try state(
                epoch: joinedEpoch + 2,
                key: formerAdminKey,
                members: everyone,
                admins: [creator, formerAdmin, coAdmin],
                signedBy: coAdmin
            )),
            "later": Delivery(sender: formerAdmin, payload: try state(
                epoch: joinedEpoch + 3,
                key: laterKey,
                members: everyone + [newcomer],
                admins: [creator, formerAdmin, coAdmin, newcomer],
                signedBy: formerAdmin
            ))
        ]
        let (device, coordinator) = try makeJoinedDevice()
        deliver(try order.map { try #require(deliveries[$0]) }, to: coordinator)
        #expect(device.groupStore.key(forGroupID: groupID) == laterKey)

        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(epoch: joinedEpoch + 1))

        expectCreatorsState(on: device, epoch: joinedEpoch + 1)
    }

    // MARK: - A second state of an epoch

    /// The creator takes the role from the former admin and from the
    /// newcomer, who was an admin too. One epoch later the co-admin signs a
    /// state that names `coAdminNames` as admins, and the newcomer signs
    /// one that keeps every admin and adds me. The former admin then
    /// changes the group.
    private func statesAroundTwoStatesOfOneEpoch(
        newcomersKey: Data,
        coAdminNames: [Identity]
    ) throws -> (invite: Data, demotion: Delivery, fromCoAdmin: Delivery, fromNewcomer: Delivery, fromFormerAdmin: Delivery) {
        let members = everyone + [newcomer]
        return (
            invite: try state(
                epoch: joinedEpoch,
                key: joinedKey,
                members: members,
                admins: [creator, formerAdmin, coAdmin, newcomer],
                signedBy: creator
            ),
            demotion: Delivery(sender: creator, payload: try state(
                epoch: joinedEpoch + 1,
                key: creatorKey,
                members: members,
                admins: [creator, coAdmin],
                signedBy: creator
            )),
            fromCoAdmin: Delivery(sender: coAdmin, payload: try state(
                epoch: joinedEpoch + 2,
                key: Data(repeating: 0x05, count: 32),
                members: members,
                admins: coAdminNames,
                signedBy: coAdmin
            )),
            fromNewcomer: Delivery(sender: newcomer, payload: try state(
                epoch: joinedEpoch + 2,
                key: newcomersKey,
                members: members,
                admins: [creator, formerAdmin, coAdmin, newcomer, me],
                signedBy: newcomer
            )),
            fromFormerAdmin: Delivery(sender: formerAdmin, payload: try state(
                epoch: joinedEpoch + 3,
                key: formerAdminKey,
                members: members,
                admins: [creator, coAdmin, formerAdmin],
                signedBy: formerAdmin
            ))
        )
    }

    /// A key for the newcomer's state on either side of the co-admin's.
    private func newcomersKey(isSmaller: Bool) -> Data {
        Data(repeating: isSmaller ? 0x04 : 0x06, count: 32)
    }

    @Test(
        "A promotion counts against the creator's older state when the device holds another state of its epoch, in every order of the states before and with either key the smaller one",
        arguments: [false, true], [false, true]
    )
    func promotionCountsNextToAnotherStateOfItsEpoch(newcomersKeyIsSmaller: Bool, coAdminNamesTheNewcomer: Bool) throws {
        // The co-admin gives the role back to the former admin, and with
        // `coAdminNamesTheNewcomer` to the newcomer too. Its state then
        // names the signer of the other state of its epoch, so that either
        // of the two can take the other's place on the device.
        let states = try statesAroundTwoStatesOfOneEpoch(
            newcomersKey: newcomersKey(isSmaller: newcomersKeyIsSmaller),
            coAdminNames: [creator, coAdmin, formerAdmin] + (coAdminNamesTheNewcomer ? [newcomer] : [])
        )
        for order in everyOrder(of: [states.fromCoAdmin, states.fromNewcomer, states.fromFormerAdmin]) {
            let (device, coordinator) = try makeJoinedDevice(sendsInvite: false)
            coordinator.handleGroupInvitePayload(from: creator.peerID, payload: states.invite)
            deliver(order, to: coordinator)
            let names = order.map(\.sender.nickname).joined(separator: ", ")
            // Every state that the device can hold at that point names the
            // former admin, so its state is applied in every order.
            #expect(device.groupStore.key(forGroupID: groupID) == formerAdminKey, "\(names)")

            // The creator's older state names the co-admin, whose state
            // names the former admin.
            deliver([states.demotion], to: coordinator)

            let end = held(on: device)
            #expect(end?.epoch == joinedEpoch + 3, "\(names)")
            #expect(end?.key == formerAdminKey, "\(names)")
            #expect(end?.admins == Set([creator, coAdmin, formerAdmin].map(\.fingerprint)), "\(names)")
        }
    }

    @Test(
        "A second state of an epoch from an admin the creator demoted does not stand against the creator's older state, in every order of the states before and with either key the smaller one",
        arguments: [false, true], [false, true]
    )
    func secondStateOfAnEpochFromADemotedAdminGivesNoOneTheRole(newcomersKeyIsSmaller: Bool, coAdminNamesTheNewcomer: Bool) throws {
        // Here only the newcomer's state names the former admin. With
        // `coAdminNamesTheNewcomer` the co-admin gives the newcomer the
        // role at that same epoch. When the creator's older state arrives
        // after them, the newcomer's state of that epoch still gives no
        // one the role: it may have been made without the co-admin's.
        let newcomersKey = newcomersKey(isSmaller: newcomersKeyIsSmaller)
        let states = try statesAroundTwoStatesOfOneEpoch(
            newcomersKey: newcomersKey,
            coAdminNames: [creator, coAdmin] + (coAdminNamesTheNewcomer ? [newcomer] : [])
        )
        for order in everyOrder(of: [states.fromCoAdmin, states.fromNewcomer, states.fromFormerAdmin]) {
            let (device, coordinator) = try makeJoinedDevice(sendsInvite: false)
            coordinator.handleGroupInvitePayload(from: creator.peerID, payload: states.invite)
            deliver(order + [states.demotion], to: coordinator)

            let names = order.map(\.sender.nickname).joined(separator: ", ")
            let end = held(on: device)
            #expect(end?.admins.contains(formerAdmin.fingerprint) == false, "\(names)")
            #expect(end?.key != formerAdminKey, "\(names)")
            #expect(end?.key != newcomersKey, "\(names)")
            if !coAdminNamesTheNewcomer {
                #expect(end?.admins == Set([creator, coAdmin].map(\.fingerprint)), "\(names)")
            }
        }
    }

    @Test(
        "A promotion counts when another state of its epoch and key stands in its place, in either order of arrival",
        arguments: [false, true]
    )
    func promotionCountsNextToAnotherStateOfItsEpochAndKey(coAdminNamesMeToo: Bool) throws {
        // Two states of one epoch and key keep each other's signer, so a
        // fixed order of what they say decides which one the device holds.
        // One of them names me as an admin too, which decides that order.
        let members = everyone + [newcomer]
        let sharedKey = Data(repeating: 0x05, count: 32)
        let named = [creator, formerAdmin, coAdmin, newcomer]
        let invite = try state(epoch: joinedEpoch, key: joinedKey, members: members, admins: named, signedBy: creator)
        let demotion = Delivery(sender: creator, payload: try state(
            epoch: joinedEpoch + 1,
            key: creatorKey,
            members: members,
            admins: [creator, coAdmin],
            signedBy: creator
        ))
        let fromCoAdmin = Delivery(sender: coAdmin, payload: try state(
            epoch: joinedEpoch + 2,
            key: sharedKey,
            members: members,
            admins: coAdminNamesMeToo ? named + [me] : named,
            signedBy: coAdmin
        ))
        let fromNewcomer = Delivery(sender: newcomer, payload: try state(
            epoch: joinedEpoch + 2,
            key: sharedKey,
            members: members,
            admins: coAdminNamesMeToo ? named : named + [me],
            signedBy: newcomer
        ))
        let fromFormerAdmin = Delivery(sender: formerAdmin, payload: try state(
            epoch: joinedEpoch + 3,
            key: formerAdminKey,
            members: members,
            admins: named,
            signedBy: formerAdmin
        ))
        var signersOfTheStateThatStood = Set<String?>()
        for order in everyOrder(of: [fromCoAdmin, fromNewcomer]) {
            let (device, coordinator) = try makeJoinedDevice(sendsInvite: false)
            coordinator.handleGroupInvitePayload(from: creator.peerID, payload: invite)
            deliver(order, to: coordinator)
            signersOfTheStateThatStood.insert(device.groupStore.stateLineage(forGroupID: groupID)?.steps.last?.signer)
            deliver([fromFormerAdmin, demotion], to: coordinator)

            let names = order.map(\.sender.nickname).joined(separator: ", ")
            let end = held(on: device)
            #expect(end?.epoch == joinedEpoch + 3, "\(names)")
            #expect(end?.key == formerAdminKey, "\(names)")
        }
        // The same state stands in both orders, the co-admin's or the
        // newcomer's.
        #expect(signersOfTheStateThatStood == [coAdmin.adminID] || signersOfTheStateThatStood == [newcomer.adminID])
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

    @Test("A removal notice that reaches a member who stays leaves nothing behind", arguments: [false, true])
    func removalNoticeLeavesNothingBehindForAMemberWhoStays(storedStateIsTheFormerAdmins: Bool) throws {
        let (device, coordinator) = try makeJoinedDevice()
        let signer = storedStateIsTheFormerAdmins ? formerAdmin : coAdmin
        coordinator.handleGroupKeyUpdatePayload(from: signer.peerID, payload: try state(
            epoch: joinedEpoch + 3,
            key: formerAdminKey,
            members: everyone,
            admins: [creator, formerAdmin, coAdmin],
            signedBy: signer
        ))
        let lineage = device.groupStore.stateLineage(forGroupID: groupID)

        // It comes in the creator's own session, and only its key tells it
        // from the creator's state of that epoch. Such a state would raise
        // the epoch below which the record takes nothing from the creator.
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try state(
            epoch: joinedEpoch + 2,
            key: GroupStatePayload.removalNoticeKey,
            members: [creator, coAdmin, me],
            admins: [creator, coAdmin],
            signedBy: creator
        ))

        #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 3)
        #expect(device.groupStore.key(forGroupID: groupID) == formerAdminKey)
        #expect(device.groupStore.stateLineage(forGroupID: groupID) == lineage)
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

    // MARK: - A kept co-admin's fingerprint under another signing key

    /// The fingerprint of the co-admin the creator keeps, under a signing key
    /// that the former admin holds. A state carries the signing key of every
    /// member, and an admin writes those of all members but the creator.
    private let coAdminUnderAnotherKey = Identity(seed: 0xB3, nickname: "co-admin")
    /// The Nostr key the former admin sends from when it signs under that key.
    private let otherKeysNostrKey = String(repeating: "e5", count: 32)
    private let secondFormerAdminKey = Data(repeating: 0x0B, count: 32)

    private var everyoneWithTheOtherKey: [Identity] { [creator, formerAdmin, coAdminUnderAnotherKey, me] }

    /// A state signed under the other key, as the co-admin. It names the
    /// Nostr key it is sent from in its signer's entry.
    private func stateUnderTheOtherKey(epoch: UInt32, key: Data, extraAdmins: [Identity] = []) throws -> Data {
        try state(
            epoch: epoch,
            key: key,
            members: everyoneWithTheOtherKey + extraAdmins,
            admins: [creator, formerAdmin, coAdminUnderAnotherKey] + extraAdmins,
            signerNostrKey: otherKeysNostrKey,
            signedBy: coAdminUnderAnotherKey
        )
    }

    private func signingKeyStored(for identity: Identity, on device: Device) -> Data? {
        device.groupStore.group(withID: groupID)?.members.first { $0.fingerprint == identity.fingerprint }?.signingKey
    }

    @Test("The removed admin cannot keep the group by signing as a co-admin the creator kept, under a signing key of its own")
    func stateSignedAsAKeptCoAdminUnderAnotherKeyGivesWay() throws {
        let (device, coordinator) = try makeJoinedDevice()
        // The former admin's state gives the co-admin's fingerprint another
        // signing key. A device that has the co-admin's key refuses it.
        coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: try state(
            epoch: joinedEpoch + 500,
            key: formerAdminKey,
            members: everyoneWithTheOtherKey,
            admins: [creator, formerAdmin, coAdminUnderAnotherKey],
            signedBy: formerAdmin
        ))
        #expect(signingKeyStored(for: coAdmin, on: device) == coAdmin.member.signingKey)
        // It then signs under that key and sends the state from a Nostr key
        // of its own. No Noise session is open under the co-admin's
        // fingerprint, so this is the only way in.
        let relay = relayPeer(sendingFrom: otherKeysNostrKey, on: device)
        coordinator.handleGroupKeyUpdatePayload(
            from: relay,
            payload: try stateUnderTheOtherKey(epoch: joinedEpoch + 501, key: smallestKey)
        )
        #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch)

        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(epoch: joinedEpoch + 1))

        expectCreatorsState(on: device, epoch: joinedEpoch + 1)
        #expect(signingKeyStored(for: coAdmin, on: device) == coAdmin.member.signingKey)

        // The creator's state names the co-admin's own key, so nothing more
        // passes under the other one.
        coordinator.handleGroupKeyUpdatePayload(
            from: relay,
            payload: try stateUnderTheOtherKey(epoch: joinedEpoch + 502, key: smallestKey)
        )
        expectCreatorsState(on: device, epoch: joinedEpoch + 1)
    }

    @Test("Nor by taking that co-admin out of the group and putting its fingerprint back under another signing key")
    func coAdminPutBackUnderAnotherKeyGivesWay() throws {
        let (device, coordinator) = try makeJoinedDevice()
        coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: try state(
            epoch: joinedEpoch + 500,
            key: formerAdminKey,
            members: [creator, formerAdmin, me],
            admins: [creator, formerAdmin],
            signedBy: formerAdmin
        ))
        #expect(device.groupStore.group(withID: groupID)?.isMember(fingerprint: coAdmin.fingerprint) == false)
        coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: try state(
            epoch: joinedEpoch + 501,
            key: secondFormerAdminKey,
            members: everyoneWithTheOtherKey,
            admins: [creator, formerAdmin, coAdminUnderAnotherKey],
            signedBy: formerAdmin
        ))
        coordinator.handleGroupKeyUpdatePayload(
            from: relayPeer(sendingFrom: otherKeysNostrKey, on: device),
            payload: try stateUnderTheOtherKey(epoch: joinedEpoch + 502, key: smallestKey)
        )
        #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 502)

        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(epoch: joinedEpoch + 1))

        expectCreatorsState(on: device, epoch: joinedEpoch + 1)
        #expect(signingKeyStored(for: coAdmin, on: device) == coAdmin.member.signingKey)
    }

    @Test("A late state under the other signing key gives no one the role")
    func lateStateUnderAnotherKeyGivesNoOneTheRole() throws {
        let (device, coordinator) = try makeJoinedDevice()
        // The former admin takes the co-admin out and puts its fingerprint
        // back under the other key. It also names the newcomer an admin, and
        // the newcomer signs the state the device holds.
        coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: try state(
            epoch: joinedEpoch + 499,
            key: smallestKey,
            members: [creator, formerAdmin, me],
            admins: [creator, formerAdmin],
            signedBy: formerAdmin
        ))
        coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: try state(
            epoch: joinedEpoch + 500,
            key: formerAdminKey,
            members: everyoneWithTheOtherKey + [newcomer],
            admins: [creator, formerAdmin, coAdminUnderAnotherKey, newcomer],
            signedBy: formerAdmin
        ))
        coordinator.handleGroupKeyUpdatePayload(from: newcomer.peerID, payload: try state(
            epoch: joinedEpoch + 502,
            key: secondFormerAdminKey,
            members: everyoneWithTheOtherKey + [newcomer],
            admins: [creator, formerAdmin, coAdminUnderAnotherKey, newcomer],
            signedBy: newcomer
        ))
        #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 502)
        #expect(signingKeyStored(for: coAdmin, on: device) == coAdminUnderAnotherKey.member.signingKey)
        // A state of the epoch between them, signed under the other key as
        // the co-admin, names the newcomer too. It arrives too late to be
        // applied.
        coordinator.handleGroupKeyUpdatePayload(
            from: relayPeer(sendingFrom: otherKeysNostrKey, on: device),
            payload: try stateUnderTheOtherKey(epoch: joinedEpoch + 501, key: smallestKey, extraAdmins: [newcomer])
        )
        #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 502)

        // The creator keeps the co-admin, but not under that key.
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(epoch: joinedEpoch + 1))

        expectCreatorsState(on: device, epoch: joinedEpoch + 1)
    }

    @Test("A state that gives the signer of another state of its epoch and key another signing key is refused in either order")
    func stateThatGivesTheOtherSignerAnotherKeyIsRefusedInEitherOrder() throws {
        let sharedKey = Data(repeating: 0x33, count: 32)
        // A key that sorts before the co-admin's own, so that the fixed order
        // of what the two states say favours the former admin's state.
        var underAnEarlierKey = coAdminUnderAnotherKey
        while !underAnEarlierKey.member.signingKey.lexicographicallyPrecedes(coAdmin.member.signingKey) {
            underAnEarlierKey = Identity(seed: 0xB3, nickname: "co-admin")
        }
        let fromCoAdmin = Delivery(sender: coAdmin, payload: try state(
            epoch: joinedEpoch + 1,
            key: sharedKey,
            members: everyone,
            admins: [creator, formerAdmin, coAdmin],
            signedBy: coAdmin
        ))
        let fromFormerAdmin = Delivery(sender: formerAdmin, payload: try state(
            epoch: joinedEpoch + 1,
            key: sharedKey,
            members: [creator, formerAdmin, underAnEarlierKey, me],
            admins: [creator, formerAdmin, underAnEarlierKey],
            signedBy: formerAdmin
        ))
        var ends: [Data?] = []
        for order in everyOrder(of: [fromCoAdmin, fromFormerAdmin]) {
            let (device, coordinator) = try makeJoinedDevice()
            deliver(order, to: coordinator)

            #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 1)
            #expect(device.groupStore.key(forGroupID: groupID) == sharedKey)
            ends.append(signingKeyStored(for: coAdmin, on: device))
        }
        #expect(ends == [coAdmin.member.signingKey, coAdmin.member.signingKey])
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

    /// Lets `promoter` name two more admins, who then change the group in
    /// turn. They sign more states than a device keeps in full, and neither
    /// signs two in a row. Returns the second of them and the last epoch.
    private func sendLongRunFromTwoAdminsInTurn(
        namedBy promoter: Identity,
        to device: Device,
        on coordinator: ChatGroupCoordinator
    ) throws -> (second: Identity, lastEpoch: UInt32) {
        let second = Identity(seed: 0xD5, nickname: "second newcomer")
        device.authenticatedPeers[second.peerID] = second.fingerprint
        let members = everyone + [newcomer, second]
        let admins = [creator, formerAdmin, coAdmin, newcomer, second]
        coordinator.handleGroupKeyUpdatePayload(from: promoter.peerID, payload: try state(
            epoch: joinedEpoch + 2,
            key: Data(repeating: 0x21, count: 32),
            members: members,
            admins: admins,
            signedBy: promoter
        ))
        let count = UInt32(GroupStore.StateLineage.maxSteps) + 8
        for ahead in 1...count {
            let signer = ahead.isMultiple(of: 2) ? second : newcomer
            coordinator.handleGroupKeyUpdatePayload(from: signer.peerID, payload: try state(
                epoch: joinedEpoch + 2 + ahead,
                key: Data(repeating: 0x30, count: 32),
                members: members,
                admins: admins,
                signedBy: signer
            ))
        }
        #expect(device.groupStore.group(withID: groupID)?.epoch == joinedEpoch + 2 + count)
        return (second, joinedEpoch + 2 + count)
    }

    @Test(
        "Changes that two admins make in turn do not hide which admin gave them the role",
        arguments: [true, false]
    )
    func longRunFromTwoPromotedAdminsInTurnFollowsTheAdminThatNamedThem(namedByAKeptCoAdmin: Bool) throws {
        let (device, coordinator) = try makeJoinedDevice()
        let (second, lastEpoch) = try sendLongRunFromTwoAdminsInTurn(
            namedBy: namedByAKeptCoAdmin ? coAdmin : formerAdmin,
            to: device,
            on: coordinator
        )

        // The creator's state from before the promotion keeps the co-admin
        // and removes the former admin.
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(epoch: joinedEpoch + 1))

        if namedByAKeptCoAdmin {
            #expect(device.groupStore.group(withID: groupID)?.epoch == lastEpoch)
            #expect(device.groupStore.group(withID: groupID)?.isAdmin(fingerprint: second.fingerprint) == true)
        } else {
            expectCreatorsState(on: device, epoch: joinedEpoch + 1)
        }
    }

    @Test("A long record is still whole after the app restarts, and a panic wipe leaves nothing of it")
    func longRecordSurvivesARestart() throws {
        let disk = try StoreOnDisk()
        defer { disk.remove() }
        let lastEpoch: UInt32
        do {
            let (device, coordinator) = try makeJoinedDevice(groupStore: disk.open())
            lastEpoch = try sendLongRunFromTwoAdminsInTurn(namedBy: coAdmin, to: device, on: coordinator).lastEpoch
        }

        // A new store reads what the first one saved.
        let (device, coordinator) = try makeJoinedDevice(groupStore: disk.open(), sendsInvite: false)
        let record = try #require(device.groupStore.stateLineage(forGroupID: groupID))
        #expect(record.steps.count == GroupStore.StateLineage.maxSteps)
        #expect(record.earlierRuns?.first?.signers.first?.admin == coAdmin.adminID)
        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(epoch: joinedEpoch + 1))
        #expect(device.groupStore.group(withID: groupID)?.epoch == lastEpoch)

        device.groupStore.wipe()
        #expect(!FileManager.default.fileExists(atPath: disk.fileURL.path))
        #expect(disk.open().stateLineage(forGroupID: groupID) == nil)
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

    // MARK: - States that share an epoch and a key

    @Test("A state that corrects the admins at the stored epoch and key stands, and is on record as its signer's, in every order of arrival")
    func correctedAdminsAtTheSameEpochAndKeyStandInEveryOrder() throws {
        // The co-admin takes the role from the former admin and keeps it as
        // a member, so the former admin learns the new key. It signs that
        // epoch and key again with itself still an admin. The creator's
        // older state, which takes the role away too, arrives at any time.
        let sharedKey = Data(repeating: 0x05, count: 32)
        let withTheFormerAdmin = [creator, formerAdmin, coAdmin]
        let invite = Delivery(sender: creator, payload: try state(
            epoch: joinedEpoch,
            key: joinedKey,
            members: everyone,
            admins: withTheFormerAdmin,
            signedBy: creator
        ))
        let demotion = Delivery(sender: creator, payload: try state(
            epoch: joinedEpoch + 1,
            key: creatorKey,
            members: everyone,
            admins: [creator, coAdmin],
            signedBy: creator
        ))
        let corrected = Delivery(sender: coAdmin, payload: try state(
            epoch: joinedEpoch + 2,
            key: sharedKey,
            members: everyone,
            admins: [creator, coAdmin],
            signedBy: coAdmin
        ))
        let signedAgain = Delivery(sender: formerAdmin, payload: try state(
            epoch: joinedEpoch + 2,
            key: sharedKey,
            members: everyone,
            admins: withTheFormerAdmin,
            signedBy: formerAdmin
        ))
        let names = [
            invite.payload: "invite",
            demotion.payload: "demotion",
            corrected.payload: "co-admin's state",
            signedAgain.payload: "former admin's copy"
        ]
        for order in everyOrder(of: [invite, demotion, corrected, signedAgain]) {
            // The first state to arrive is the one the device joins with.
            let (device, coordinator) = try makeJoinedDevice(sendsInvite: false)
            deliver(order, to: coordinator)

            let orderNames = order.compactMap { names[$0.payload] }.joined(separator: ", ")
            let end = held(on: device)
            #expect(end?.epoch == joinedEpoch + 2, "\(orderNames)")
            #expect(end?.key == sharedKey, "\(orderNames)")
            #expect(end?.members == Set(everyone.map(\.fingerprint)), "\(orderNames)")
            #expect(end?.admins == Set([creator, coAdmin].map(\.fingerprint)), "\(orderNames)")
            let record = device.groupStore.stateLineage(forGroupID: groupID)
            #expect(record?.steps.last?.signer == coAdmin.adminID, "\(orderNames)")
        }
    }

    @Test("Two states of one epoch and key whose signers keep each other as admins settle on the same one in either order")
    func sameEpochAndKeyStatesThatKeepEachOthersSignerSettleInEitherOrder() throws {
        let sharedKey = Data(repeating: 0x05, count: 32)
        let admins = [creator, formerAdmin, coAdmin]
        let fromCoAdmin = Delivery(sender: coAdmin, payload: try state(
            epoch: joinedEpoch + 1,
            key: sharedKey,
            members: everyone,
            admins: admins,
            signedBy: coAdmin
        ))
        let fromFormerAdmin = Delivery(sender: formerAdmin, payload: try state(
            epoch: joinedEpoch + 1,
            key: sharedKey,
            members: everyone + [newcomer],
            admins: admins,
            signedBy: formerAdmin
        ))
        var ends: [Held?] = []
        for order in everyOrder(of: [fromCoAdmin, fromFormerAdmin]) {
            let (device, coordinator) = try makeJoinedDevice()
            deliver(order, to: coordinator)

            let end = held(on: device)
            ends.append(end)
            #expect(end?.epoch == joinedEpoch + 1)
            #expect(end?.key == sharedKey)
            // The record names the signer of the state that stands.
            let signer = end?.members.contains(newcomer.fingerprint) == true ? formerAdmin : coAdmin
            #expect(device.groupStore.stateLineage(forGroupID: groupID)?.steps.last?.signer == signer.adminID)
        }
        #expect(ends.count == 2)
        #expect(ends.first == ends.last)
    }

    @Test("A co-admin's state at the epoch and key of the creator's state does not change what the creator's state says, in either order")
    func coAdminDoesNotChangeTheCreatorsStateAtItsEpochAndKey() throws {
        let fromCreator = Delivery(sender: creator, payload: try state(
            epoch: joinedEpoch + 1,
            key: creatorKey,
            members: everyone,
            admins: [creator, formerAdmin, coAdmin],
            signedBy: creator
        ))
        let fromFormerAdmin = Delivery(sender: formerAdmin, payload: try state(
            epoch: joinedEpoch + 1,
            key: creatorKey,
            members: everyone + [newcomer],
            admins: [creator, formerAdmin, coAdmin, newcomer],
            signedBy: formerAdmin
        ))
        for order in everyOrder(of: [fromCreator, fromFormerAdmin]) {
            let (device, coordinator) = try makeJoinedDevice()
            deliver(order, to: coordinator)

            let names = order.map(\.sender.nickname).joined(separator: ", ")
            let end = held(on: device)
            #expect(end?.epoch == joinedEpoch + 1, "\(names)")
            #expect(end?.key == creatorKey, "\(names)")
            #expect(end?.members == Set(everyone.map(\.fingerprint)), "\(names)")
            #expect(end?.admins == Set([creator, formerAdmin, coAdmin].map(\.fingerprint)), "\(names)")
        }
    }

    @Test("A copy of the removed admin's state that differs only in the Nostr keys it lists is still a copy")
    func copyWithOtherNostrKeysIsStillACopy() throws {
        let (device, coordinator) = try makeJoinedDevice()
        // Every device adds the Nostr keys it knows to the roster it stores,
        // so the copy an admin sends on can list other ones.
        let fork = try formerAdminState(epoch: joinedEpoch + 1, key: smallestKey)
        let copy = try state(
            epoch: joinedEpoch + 1,
            key: smallestKey,
            members: everyone,
            admins: [creator, formerAdmin, coAdmin],
            creatorNostrKey: creatorNostrKey,
            signedBy: coAdmin
        )
        coordinator.handleGroupKeyUpdatePayload(from: formerAdmin.peerID, payload: fork)
        coordinator.handleGroupKeyUpdatePayload(from: coAdmin.peerID, payload: copy)
        #expect(device.groupStore.key(forGroupID: groupID) == smallestKey)
        #expect(device.groupStore.stateLineage(forGroupID: groupID)?.steps.last?.signer == formerAdmin.adminID)

        coordinator.handleGroupKeyUpdatePayload(from: creator.peerID, payload: try removal(epoch: joinedEpoch + 1))

        expectCreatorsState(on: device, epoch: joinedEpoch + 1)
    }
}

extension GroupRemovedAdminStateTests {
    /// What a device keeps of who signed a group's states, read next to a
    /// record that keeps everything. The record is a plain value, and these
    /// tests drive nothing but the record, so they are not on the main actor.
    /// The tests above hold the main actor while they run, and these are the
    /// long ones.
    @Suite("What a device keeps of who signed a group's states answers like a complete record")
    struct SignerRecord {

        // MARK: - Fixtures

        private let creator = Identity(seed: 0xC1, nickname: "creator")
        /// The co-admin the creator removes or demotes.
        private let formerAdmin = Identity(seed: 0xA2, nickname: "former admin")
        /// A co-admin the creator keeps.
        private let coAdmin = Identity(seed: 0xB3, nickname: "co-admin")
        private let me = Identity(seed: 0x0E, nickname: "me")
        private let newcomer = Identity(seed: 0xD4, nickname: "newcomer")
        private let joinedEpoch: UInt32 = 3

        // MARK: - A record longer than a device keeps in full

        private typealias Step = GroupStore.StateLineage.Step

        /// A record that keeps every step, read the way `StateLineage.stands`
        /// reads a record that has lost nothing.
        private struct CompleteRecord {
            var floorEpoch: UInt32
            var steps: [Step] = []
            /// The states that the device does not hold, as they came: too
            /// late to be applied, or of an epoch at which it holds another.
            var unapplied: [Step] = []

            var currentEpoch: UInt32 { steps.last?.epoch ?? floorEpoch }

            /// Keeps a state that was not applied. At an epoch whose state
            /// the device holds, it keeps none that names the admins of that
            /// state, or admins that another signer named there before.
            mutating func recordUnapplied(_ step: Step) -> Bool {
                guard step.epoch > floorEpoch, step.epoch <= currentEpoch else { return false }
                if let applied = steps.first(where: { $0.epoch == step.epoch }) {
                    let heardFromAnotherSigner = unapplied.contains {
                        $0.epoch == step.epoch && $0.signer != step.signer && Set($0.admins) == Set(step.admins)
                    }
                    guard Set(applied.admins) != Set(step.admins), !heardFromAnotherSigner else { return false }
                }
                unapplied.append(step)
                return true
            }

            /// The state that gives way at its epoch stays as one that was
            /// not applied, unless it names the admins of the new one.
            mutating func record(_ step: Step) {
                unapplied += steps.filter { $0.epoch == step.epoch && Set($0.admins) != Set(step.admins) }
                steps.removeAll { $0.epoch == step.epoch }
                steps.append(step)
            }

            mutating func raiseFloor(below epoch: UInt32) {
                guard epoch > floorEpoch, epoch <= currentEpoch else { return }
                floorEpoch = epoch - 1
                steps.removeAll { $0.epoch < epoch }
                unapplied.removeAll { $0.epoch <= epoch }
            }

            func stands(againstCreatorStateAt epoch: UInt32, naming admins: [String], localSigner: String) -> Bool {
                guard epoch > floorEpoch, epoch <= currentEpoch else { return true }
                var authorized = Set(admins)
                if epoch == currentEpoch, let stored = steps.last {
                    return authorized.contains(stored.signer ?? localSigner)
                }
                var storedSignerHoldsRole = false
                let late = unapplied.filter { $0.epoch > epoch }.sorted { $0.epoch < $1.epoch }
                var read = 0
                for step in steps where step.epoch > epoch {
                    // The unapplied states below this step give the role to
                    // the admins they name, epoch by epoch, when their signer
                    // holds it before that epoch.
                    while read < late.count, late[read].epoch < step.epoch {
                        let lateEpoch = late[read].epoch
                        let holders = authorized
                        while read < late.count, late[read].epoch == lateEpoch {
                            if holders.contains(late[read].signer ?? localSigner) {
                                authorized.formUnion(late[read].admins)
                            }
                            read += 1
                        }
                    }
                    // The step and the unapplied states of its epoch count
                    // when their signer holds the role before that epoch.
                    let holders = authorized
                    storedSignerHoldsRole = holders.contains(step.signer ?? localSigner)
                    if storedSignerHoldsRole {
                        authorized = Set(step.admins)
                    }
                    while read < late.count, late[read].epoch == step.epoch {
                        if holders.contains(late[read].signer ?? localSigner) {
                            authorized.formUnion(late[read].admins)
                        }
                        read += 1
                    }
                }
                return storedSignerHoldsRole
            }
        }

        /// What a device keeps of a sequence of states, next to the complete
        /// record of the same sequence.
        private struct RecordPair {
            private(set) var kept: GroupStore.StateLineage
            private(set) var complete: CompleteRecord
            /// The fingerprint of the device that keeps the record.
            let localSigner: String

            init(floorEpoch: UInt32, localSigner: String) {
                kept = GroupStore.StateLineage(floorEpoch: floorEpoch)
                complete = CompleteRecord(floorEpoch: floorEpoch)
                self.localSigner = localSigner
            }

            /// Records a state `epochsAhead` above the stored one. With zero it
            /// takes the place of the stored state at its epoch, as a state
            /// with a smaller key does. A nil `signer` is this device.
            mutating func record(signedBy signer: String?, naming admins: [String], epochsAhead: UInt32 = 1) {
                let step = Step(epoch: complete.currentEpoch + epochsAhead, signer: signer, admins: admins)
                kept.record(step)
                complete.record(step)
            }

            /// Notes that the stored state stood against a state from the
            /// creator at `epoch`.
            mutating func raiseFloor(below epoch: UInt32) {
                kept.raiseFloor(below: epoch)
                complete.raiseFloor(below: epoch)
            }

            /// Notes a state that was not applied: of an earlier epoch, or
            /// of the stored one. Returns whether the kept record takes it.
            /// The complete record then takes it too, so the two are compared
            /// on the states that a device keeps.
            @discardableResult
            mutating func recordUnapplied(atEpoch epoch: UInt32, signedBy signer: String, naming admins: [String]) -> Bool {
                let step = Step(epoch: epoch, signer: signer, admins: admins)
                guard kept.recordUnapplied(step) else { return false }
                let takenByTheCompleteRecord = complete.recordUnapplied(step)
                #expect(takenByTheCompleteRecord, "the kept record took a state at epoch \(epoch) that the complete record takes for a copy")
                return true
            }

            /// The creator states that the two records answer differently, out
            /// of one for each of `adminLists` at every epoch up to one above
            /// the stored state. The epochs start at `lowest`, or below the
            /// floor. The comparison is long, so it gives up its thread after
            /// every epoch: the tests that run next to this one need it too.
            func differences(naming adminLists: [[String]], fromEpoch lowest: UInt32? = nil) async -> [String] {
                var differences: [String] = []
                let lowest = lowest ?? (complete.floorEpoch == 0 ? 0 : complete.floorEpoch - 1)
                for epoch in lowest...(complete.currentEpoch + 1) {
                    for admins in adminLists {
                        let expected = complete.stands(againstCreatorStateAt: epoch, naming: admins, localSigner: localSigner)
                        let answer = kept.stands(againstCreatorStateAt: epoch, naming: admins, localSigner: localSigner)
                        if answer != expected {
                            differences.append("epoch \(epoch) naming \(admins): \(answer) instead of \(expected)")
                        }
                    }
                    await Task.yield()
                }
                return differences
            }
        }

        /// More states than a device keeps in full.
        private var longRun: Int { GroupStore.StateLineage.maxSteps + 8 }

        /// Expects the kept record to answer like the complete one for creator
        /// states that name no admin, each of `names` alone, each next to the
        /// one after it, and all of them.
        private func expectSameAnswers(
            _ pair: RecordPair,
            naming names: [String],
            sourceLocation: SourceLocation = #_sourceLocation
        ) async {
            #expect(pair.kept.floorEpoch == pair.complete.floorEpoch, sourceLocation: sourceLocation)
            #expect(pair.kept.currentEpoch == pair.complete.currentEpoch, sourceLocation: sourceLocation)
            var adminLists: [[String]] = [[], names]
            adminLists += names.map { [$0] }
            adminLists += zip(names, names.dropFirst()).map { [$0, $1] }
            let differences = await pair.differences(naming: adminLists)
            #expect(
                differences.isEmpty,
                "\(differences.count) creator states at epoch \(pair.complete.currentEpoch), first: \(differences.prefix(3))",
                sourceLocation: sourceLocation
            )
        }

        @Test("A long record answers like the complete one when an admin that a co-admin named makes every change")
        func longRecordOfOnePromotedAdminAnswersLikeTheCompleteOne() async {
            let named = [creator, coAdmin, newcomer].map(\.fingerprint)
            var pair = RecordPair(floorEpoch: joinedEpoch, localSigner: me.fingerprint)
            // The gap leaves room for a creator state from before the promotion.
            pair.record(signedBy: coAdmin.fingerprint, naming: named, epochsAhead: 2)
            for _ in 0..<longRun {
                pair.record(signedBy: newcomer.fingerprint, naming: named)
                await expectSameAnswers(pair, naming: named + [formerAdmin.fingerprint])
            }
        }

        @Test("A long record answers like the complete one when two admins that a co-admin named change the group in turn")
        func longRecordOfTwoPromotedAdminsInTurnAnswersLikeTheCompleteOne() async {
            let second = "second newcomer"
            let named = [creator, coAdmin, newcomer].map(\.fingerprint) + [second]
            var pair = RecordPair(floorEpoch: joinedEpoch, localSigner: me.fingerprint)
            pair.record(signedBy: coAdmin.fingerprint, naming: named, epochsAhead: 2)
            for turn in 0..<longRun {
                pair.record(signedBy: turn.isMultiple(of: 2) ? newcomer.fingerprint : second, naming: named)
                await expectSameAnswers(pair, naming: named + [formerAdmin.fingerprint])
            }
        }

        @Test(
            "A long record answers like the complete one when each admin names the next one",
            arguments: [true, false]
        )
        func longRecordOfAdminsThatEachNameTheNextAnswersLikeTheCompleteOne(earlierAdminsKeepTheRole: Bool) async {
            // The co-admin names the first admin of the chain, that one names
            // the second, and so on. Each of them signs one state.
            let chain = [coAdmin.fingerprint] + (1...longRun).map { "admin \($0)" }
            var pair = RecordPair(floorEpoch: joinedEpoch, localSigner: me.fingerprint)
            for (index, signer) in chain.dropLast().enumerated() {
                let named = earlierAdminsKeepTheRole ? Array(chain[...(index + 1)]) : [chain[index + 1]]
                pair.record(signedBy: signer, naming: [creator.fingerprint] + named, epochsAhead: index == 0 ? 2 : 1)
                if index + 2 >= GroupStore.StateLineage.maxSteps {
                    await expectSameAnswers(pair, naming: [creator.fingerprint] + chain)
                }
            }
        }

        @Test("A long record answers like the complete one when the admin that named the others is removed on the way")
        func longRecordWithARemovedAdminInTheChainAnswersLikeTheCompleteOne() async {
            let second = "second newcomer"
            let everyAdmin = [creator, coAdmin, formerAdmin, newcomer].map(\.fingerprint) + [second]
            let withoutFormerAdmin = everyAdmin.filter { $0 != formerAdmin.fingerprint }
            var pair = RecordPair(floorEpoch: joinedEpoch, localSigner: me.fingerprint)
            // The co-admin names the former admin, who names the two newcomers.
            pair.record(signedBy: coAdmin.fingerprint, naming: [creator, coAdmin, formerAdmin].map(\.fingerprint), epochsAhead: 2)
            pair.record(signedBy: formerAdmin.fingerprint, naming: everyAdmin, epochsAhead: 2)
            for turn in 0..<longRun {
                pair.record(signedBy: turn.isMultiple(of: 2) ? newcomer.fingerprint : second, naming: everyAdmin)
                await expectSameAnswers(pair, naming: everyAdmin)
            }
            // The co-admin takes the former admin out again.
            pair.record(signedBy: coAdmin.fingerprint, naming: withoutFormerAdmin, epochsAhead: 2)
            for turn in 0..<longRun {
                pair.record(signedBy: turn.isMultiple(of: 2) ? newcomer.fingerprint : second, naming: withoutFormerAdmin)
                await expectSameAnswers(pair, naming: everyAdmin)
            }
        }

        @Test("A long record answers like the complete one when this device makes most of the changes")
        func longRecordOfMyOwnChangesAnswersLikeTheCompleteOne() async {
            let base = [creator, coAdmin, me].map(\.fingerprint)
            var pair = RecordPair(floorEpoch: joinedEpoch, localSigner: me.fingerprint)
            pair.record(signedBy: coAdmin.fingerprint, naming: base, epochsAhead: 2)
            for change in 0..<(2 * longRun) {
                // Every fifth change gives the newcomer the role or takes it
                // away, and every seventh one comes from the co-admin.
                let named = (change / 5).isMultiple(of: 2) ? base : base + [newcomer.fingerprint]
                pair.record(signedBy: change.isMultiple(of: 7) ? coAdmin.fingerprint : nil, naming: named)
                await expectSameAnswers(pair, naming: base + [newcomer.fingerprint, formerAdmin.fingerprint])
            }
        }

        @Test("A long record answers like the complete one when states take the place of others at their epoch")
        func longRecordWithStatesReplacedAtTheirEpochAnswersLikeTheCompleteOne() async {
            let second = "second newcomer"
            let withoutSecond = [creator, coAdmin, newcomer].map(\.fingerprint)
            let withSecond = withoutSecond + [second]
            var pair = RecordPair(floorEpoch: joinedEpoch, localSigner: me.fingerprint)
            pair.record(signedBy: coAdmin.fingerprint, naming: withoutSecond, epochsAhead: 2)
            for turn in 0..<longRun {
                // The newcomer names the second one, whose state with a smaller
                // key then takes that epoch. Every third time the second one
                // gives the role up there, so that no step names the signer of
                // its next state.
                pair.record(signedBy: newcomer.fingerprint, naming: withSecond)
                await expectSameAnswers(pair, naming: withSecond + [formerAdmin.fingerprint])
                pair.record(signedBy: second, naming: turn.isMultiple(of: 3) ? withoutSecond : withSecond, epochsAhead: 0)
                await expectSameAnswers(pair, naming: withSecond + [formerAdmin.fingerprint])
            }
        }

        @Test("A long record answers like the complete one after creator states that the stored state stood against")
        func longRecordAnswersLikeTheCompleteOneAfterCreatorStatesItStoodAgainst() async {
            let second = "second newcomer"
            let named = [creator, coAdmin, newcomer].map(\.fingerprint) + [second]
            var pair = RecordPair(floorEpoch: joinedEpoch, localSigner: me.fingerprint)
            pair.record(signedBy: coAdmin.fingerprint, naming: named, epochsAhead: 2)
            // The first creator state is older than some of the states that no
            // longer fit in full, the second one is newer than all of them.
            for creatorStateBehind in [UInt32(longRun) - 4, 10] {
                for turn in 0..<longRun {
                    pair.record(signedBy: turn.isMultiple(of: 2) ? newcomer.fingerprint : second, naming: named)
                    await expectSameAnswers(pair, naming: named + [formerAdmin.fingerprint])
                }
                pair.raiseFloor(below: pair.complete.currentEpoch - creatorStateBehind)
                await expectSameAnswers(pair, naming: named + [formerAdmin.fingerprint])
            }
            for turn in 0..<longRun {
                pair.record(signedBy: turn.isMultiple(of: 2) ? newcomer.fingerprint : second, naming: named)
                await expectSameAnswers(pair, naming: named + [formerAdmin.fingerprint])
            }
        }

        @Test("A record with no room left gives way to the creator's earlier states, and answers its later ones like the complete record")
        func fullRecordGivesWayToTheCreatorsEarlierStates() async throws {
            // Two admins of a full group take the role from each other with
            // every state. No state then names the signer of the next one or
            // the same admins, so each one starts a run of its own, as large as
            // a run can be.
            let others = (0..<(BitchatGroup.maxMembers - 2)).map { "member \($0)" }
            let signers = [coAdmin.fingerprint, newcomer.fingerprint]
            let runsThatFit = GroupStore.StateLineage.maxEarlierAdmins / (BitchatGroup.maxMembers + 1)
            var pair = RecordPair(floorEpoch: joinedEpoch, localSigner: me.fingerprint)
            func recordNextState() {
                let signer = signers[pair.complete.steps.count % 2]
                pair.record(signedBy: signer, naming: [creator.fingerprint, signer] + others)
            }

            // Up to here the record has room.
            for _ in 0..<(GroupStore.StateLineage.maxSteps + runsThatFit) {
                recordNextState()
            }
            #expect(pair.kept.earlierRuns?.count == runsThatFit)
            #expect(pair.kept.incompleteBelowEpoch == nil)
            await expectSameAnswers(pair, naming: signers)

            for _ in 0..<8 {
                recordNextState()
            }
            #expect(pair.kept.earlierRuns?.count == runsThatFit)
            let incompleteBelow = try #require(pair.kept.incompleteBelowEpoch)
            #expect(incompleteBelow == joinedEpoch + 8)

            // The complete record lets the stored state stand against some of
            // the creator's states from before that epoch. The kept one lets it
            // stand against none of them, whichever admins they name.
            let adminLists = [[], signers, [signers[0]], [signers[1]]]
            var standsInTheCompleteRecord = false
            for epoch in (joinedEpoch + 1)..<incompleteBelow {
                for admins in adminLists {
                    #expect(!pair.kept.stands(againstCreatorStateAt: epoch, naming: admins, localSigner: me.fingerprint))
                    if pair.complete.stands(againstCreatorStateAt: epoch, naming: admins, localSigner: me.fingerprint) {
                        standsInTheCompleteRecord = true
                    }
                }
            }
            #expect(standsInTheCompleteRecord)
            // From that epoch on, the two records agree.
            let differencesFromThere = await pair.differences(naming: adminLists, fromEpoch: incompleteBelow)
            #expect(differencesFromThere.isEmpty)

            // A creator state that the stored state stands against ends that.
            #expect(pair.kept.stands(againstCreatorStateAt: incompleteBelow, naming: signers, localSigner: me.fingerprint))
            pair.raiseFloor(below: incompleteBelow)
            #expect(pair.kept.incompleteBelowEpoch == nil)
            await expectSameAnswers(pair, naming: signers)
        }

        @Test("A record from before earlier runs were kept still loads, and that version reads a long record as its latest steps")
        func recordStoredByAnEarlierVersionStillLoads() throws {
            // The stored form before: the floor and the steps.
            struct StoredRecord: Codable, Equatable {
                let floorEpoch: UInt32
                let steps: [Step]
            }
            let admins = [creator, coAdmin, newcomer].map(\.fingerprint)
            let stored = StoredRecord(floorEpoch: joinedEpoch, steps: [
                Step(epoch: joinedEpoch + 2, signer: coAdmin.fingerprint, admins: admins),
                Step(epoch: joinedEpoch + 3, signer: nil, admins: admins),
                Step(epoch: joinedEpoch + 4, signer: newcomer.fingerprint, admins: admins)
            ])
            var loaded = try JSONDecoder().decode(GroupStore.StateLineage.self, from: JSONEncoder().encode(stored))
            var expected = GroupStore.StateLineage(floorEpoch: joinedEpoch)
            stored.steps.forEach { expected.record($0) }
            #expect(loaded == expected)
            #expect(loaded.stands(againstCreatorStateAt: joinedEpoch + 1, naming: [coAdmin.fingerprint], localSigner: me.fingerprint))
            #expect(!loaded.stands(againstCreatorStateAt: joinedEpoch + 1, naming: [formerAdmin.fingerprint], localSigner: me.fingerprint))

            // A record that fits in the steps is still stored in that form.
            let savedKeys = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(loaded)) as? [String: Any]).keys
            #expect(Set(savedKeys) == ["floorEpoch", "steps"])

            // A longer one keeps its latest steps where that version looks for
            // them. What it keeps of the earlier ones, that version does not
            // read.
            for ahead in 1...UInt32(longRun) {
                loaded.record(Step(epoch: joinedEpoch + 4 + ahead, signer: newcomer.fingerprint, admins: admins))
            }
            #expect(loaded.earlierRuns?.isEmpty == false)
            let readByEarlierVersion = try JSONDecoder().decode(StoredRecord.self, from: JSONEncoder().encode(loaded))
            #expect(readByEarlierVersion == StoredRecord(floorEpoch: joinedEpoch, steps: loaded.steps))
            #expect(readByEarlierVersion.steps.count == GroupStore.StateLineage.maxSteps)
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

        // MARK: - States that arrive too late to be applied

        @Test(
            "A record answers like the complete one when the promotion arrives after the promoted admin's states, however many those are",
            arguments: [1, GroupStore.StateLineage.maxSteps - 1, GroupStore.StateLineage.maxSteps + 8]
        )
        func recordWithALatePromotionAnswersLikeTheCompleteOne(arrivesAfter: Int) async {
            let named = [creator, coAdmin, newcomer].map(\.fingerprint)
            let kept = [creator, coAdmin].map(\.fingerprint)
            var pair = RecordPair(floorEpoch: joinedEpoch, localSigner: me.fingerprint)
            // The creator's state is one epoch above the floor and the
            // promotion one above that. The newcomer's states start after it.
            for count in 1...(longRun + 8) {
                pair.record(signedBy: newcomer.fingerprint, naming: named, epochsAhead: count == 1 ? 3 : 1)
                if count == arrivesAfter {
                    #expect(!pair.kept.stands(againstCreatorStateAt: joinedEpoch + 1, naming: kept, localSigner: me.fingerprint))
                    let taken = pair.recordUnapplied(atEpoch: joinedEpoch + 2, signedBy: coAdmin.fingerprint, naming: named)
                    #expect(taken)
                }
                if count >= arrivesAfter {
                    await expectSameAnswers(pair, naming: named + [formerAdmin.fingerprint])
                    #expect(pair.kept.stands(againstCreatorStateAt: joinedEpoch + 1, naming: kept, localSigner: me.fingerprint))
                    // The late state gives the role only through its signer.
                    #expect(!pair.kept.stands(againstCreatorStateAt: joinedEpoch + 1, naming: [formerAdmin.fingerprint], localSigner: me.fingerprint))
                    // A creator state from after the promotion finds no one
                    // that it names.
                    #expect(!pair.kept.stands(againstCreatorStateAt: joinedEpoch + 2, naming: kept, localSigner: me.fingerprint))
                }
            }
        }

        @Test("A late state gives the role and takes it from no one")
        func lateStateTakesTheRoleFromNoOne() async {
            let withNewcomer = [creator, coAdmin, newcomer].map(\.fingerprint)
            var pair = RecordPair(floorEpoch: joinedEpoch, localSigner: me.fingerprint)
            // The co-admin names the newcomer, and the device then takes the
            // newcomer's state three epochs later.
            pair.record(signedBy: coAdmin.fingerprint, naming: withNewcomer, epochsAhead: 2)
            pair.record(signedBy: newcomer.fingerprint, naming: withNewcomer, epochsAhead: 3)
            // A state from in between, in which the co-admin no longer names
            // the newcomer. The device never held it, so the stored state need
            // not come after it: another state may have named the newcomer
            // again before it signed.
            let taken = pair.recordUnapplied(
                atEpoch: joinedEpoch + 3,
                signedBy: coAdmin.fingerprint,
                naming: [creator, coAdmin].map(\.fingerprint)
            )
            #expect(taken)
            #expect(pair.kept.stands(againstCreatorStateAt: joinedEpoch + 1, naming: [coAdmin.fingerprint], localSigner: me.fingerprint))
            await expectSameAnswers(pair, naming: withNewcomer + [formerAdmin.fingerprint])
        }

        @Test("Late states leave the same record in every order of arrival")
        func lateStatesLeaveTheSameRecordInEveryOrder() {
            let admins = [creator, coAdmin, newcomer].map(\.fingerprint)
            let late = [
                Step(epoch: joinedEpoch + 4, signer: coAdmin.fingerprint, admins: admins),
                Step(epoch: joinedEpoch + 2, signer: newcomer.fingerprint, admins: Array(admins.reversed())),
                Step(epoch: joinedEpoch + 2, signer: coAdmin.fingerprint, admins: [creator.fingerprint, coAdmin.fingerprint]),
                // The same signer and epoch again, naming another admin.
                Step(epoch: joinedEpoch + 2, signer: coAdmin.fingerprint, admins: [formerAdmin.fingerprint, creator.fingerprint])
            ]
            var records: [GroupStore.StateLineage] = []
            for order in [late, Array(late.reversed()), [late[2], late[0], late[3], late[1]]] {
                var record = GroupStore.StateLineage(floorEpoch: joinedEpoch)
                record.record(Step(epoch: joinedEpoch + 9, signer: newcomer.fingerprint, admins: admins))
                for step in order {
                    let taken = record.recordUnapplied(step)
                    // A state that arrives twice changes nothing.
                    let before = record
                    let takenAgain = record.recordUnapplied(step)
                    #expect(taken && takenAgain)
                    #expect(record == before)
                }
                records.append(record)
            }
            #expect(records[0].unappliedSteps?.count == 4)
            #expect(records[0] == records[1])
            #expect(records[0] == records[2])
        }

        @Test("A late state adds nothing where it names the admins of the state applied at its epoch, or where the record has no exact place for it")
        func lateStateAddsNothingWithoutAnExactPlace() throws {
            let admins = [creator, coAdmin, newcomer].map(\.fingerprint)
            let coAdminFingerprint = coAdmin.fingerprint
            /// Offers `record` a late state at each of `epochs` and returns the
            /// epochs of the ones it takes.
            func taken(_ epochs: [UInt32], by record: inout GroupStore.StateLineage) -> [UInt32] {
                epochs.filter { record.recordUnapplied(Step(epoch: $0, signer: coAdminFingerprint, admins: admins)) }
            }
            // The device takes a state at every second epoch, more of them than
            // it keeps in full.
            var record = GroupStore.StateLineage(floorEpoch: joinedEpoch)
            let count = UInt32(longRun)
            for index in 1...count {
                record.record(Step(epoch: joinedEpoch + 2 * index, signer: newcomer.fingerprint, admins: admins))
            }
            let firstKeptInFull = try #require(record.steps.first?.epoch)
            let lastEarlier = try #require(record.earlierRuns?.last?.signers.last?.lastEpoch)
            #expect(record.earlierRuns?.first?.firstEpoch == joinedEpoch + 2)
            #expect(lastEarlier == firstKeptInFull - 2)

            // At or below the floor, above the stored state, and at the
            // stored epoch with the admins that the stored state names.
            let stored = record.currentEpoch
            #expect(taken([joinedEpoch, stored, stored + 1], by: &record).isEmpty)
            // At an epoch whose state the device applied, with the admins
            // that this state names.
            #expect(taken([firstKeptInFull, lastEarlier], by: &record).isEmpty)
            // With other admins it is another state of that epoch. It has a
            // place next to a step that is kept in full, and none in a run.
            var withOtherAdmins = record
            let otherAdmins = [creator.fingerprint, coAdminFingerprint]
            let takenWithOtherAdmins = [firstKeptInFull, stored, lastEarlier].filter {
                withOtherAdmins.recordUnapplied(Step(epoch: $0, signer: coAdminFingerprint, admins: otherAdmins))
            }
            #expect(takenWithOtherAdmins == [firstKeptInFull, stored])
            #expect(withOtherAdmins.unappliedSteps?.map(\.epoch) == [firstKeptInFull, stored])
            // Between two steps of an earlier run.
            #expect(taken([joinedEpoch + 3, lastEarlier - 1], by: &record).isEmpty)
            #expect(record.unappliedSteps == nil)
            // Before the first earlier run, after the last one, and between
            // two steps that are kept in full.
            let withAPlace = [joinedEpoch + 1, lastEarlier + 1, firstKeptInFull + 1]
            #expect(taken(withAPlace, by: &record) == withAPlace)
            #expect(record.unappliedSteps?.map(\.epoch) == withAPlace)

            // A run that was stored before runs kept their first epoch has no
            // exact place for a late state below its last step.
            var storedEarlier = GroupStore.StateLineage(floorEpoch: joinedEpoch)
            for index in 1...count {
                storedEarlier.record(Step(epoch: joinedEpoch + 2 * index, signer: newcomer.fingerprint, admins: admins))
            }
            storedEarlier.earlierRuns?[0].firstEpoch = nil
            #expect(taken([joinedEpoch + 1, lastEarlier + 1], by: &storedEarlier) == [lastEarlier + 1])
        }

        @Test("A second state of an epoch counts next to the applied one, whichever of the two the device applied and whenever it arrived")
        func secondStateOfAnEpochCountsWhicheverWasApplied() {
            let kept = [creator, coAdmin].map(\.fingerprint)
            // The co-admin names the former admin. The newcomer, which the
            // creator's state does not name either, signs that epoch too.
            let promotion = Step(
                epoch: joinedEpoch + 2,
                signer: coAdmin.fingerprint,
                admins: [creator, coAdmin, formerAdmin].map(\.fingerprint)
            )
            let other = Step(
                epoch: joinedEpoch + 2,
                signer: newcomer.fingerprint,
                admins: [creator, coAdmin, formerAdmin, newcomer].map(\.fingerprint)
            )
            let later = Step(epoch: joinedEpoch + 3, signer: formerAdmin.fingerprint, admins: promotion.admins)

            // The promotion loses the key order at the stored epoch.
            var lostTheKeyOrder = GroupStore.StateLineage(floorEpoch: joinedEpoch)
            lostTheKeyOrder.record(other)
            let takenAtTheStoredEpoch = lostTheKeyOrder.recordUnapplied(promotion)
            #expect(takenAtTheStoredEpoch)
            lostTheKeyOrder.record(later)
            // The promotion is applied, and the other state takes its place.
            var gaveWay = GroupStore.StateLineage(floorEpoch: joinedEpoch)
            gaveWay.record(promotion)
            gaveWay.record(other)
            gaveWay.record(later)
            // The promotion arrives after the former admin's state.
            var arrivedLate = GroupStore.StateLineage(floorEpoch: joinedEpoch)
            arrivedLate.record(other)
            arrivedLate.record(later)
            let takenLate = arrivedLate.recordUnapplied(promotion)
            #expect(takenLate)

            #expect(lostTheKeyOrder == gaveWay)
            #expect(lostTheKeyOrder == arrivedLate)
            #expect(lostTheKeyOrder.unappliedSteps?.map(\.signer) == [coAdmin.fingerprint])
            for record in [lostTheKeyOrder, gaveWay, arrivedLate] {
                #expect(record.stands(againstCreatorStateAt: joinedEpoch + 1, naming: kept, localSigner: me.fingerprint))
                // The promotion gives the role only through its signer.
                #expect(!record.stands(againstCreatorStateAt: joinedEpoch + 1, naming: [creator.fingerprint], localSigner: me.fingerprint))
                // A creator state of that epoch finds no one that it names.
                #expect(!record.stands(againstCreatorStateAt: joinedEpoch + 2, naming: kept, localSigner: me.fingerprint))
            }

            // A state that this device made and that gave way counts too.
            var mine = GroupStore.StateLineage(floorEpoch: joinedEpoch)
            mine.record(Step(epoch: joinedEpoch + 2, signer: nil, admins: promotion.admins))
            mine.record(other)
            mine.record(later)
            #expect(mine.stands(againstCreatorStateAt: joinedEpoch + 1, naming: [me.fingerprint], localSigner: me.fingerprint))
            #expect(!mine.stands(againstCreatorStateAt: joinedEpoch + 1, naming: kept, localSigner: me.fingerprint))
        }

        @Test(
            "A record answers like the complete one when the promotion is a second state of its epoch, however many states follow",
            arguments: [1, GroupStore.StateLineage.maxSteps - 1]
        )
        func recordWithAPromotionAtAnAppliedEpochAnswersLikeTheCompleteOne(arrivesAfter: Int) async {
            let named = [creator, coAdmin, newcomer].map(\.fingerprint)
            let kept = [creator, coAdmin].map(\.fingerprint)
            var pair = RecordPair(floorEpoch: joinedEpoch, localSigner: me.fingerprint)
            // The creator's state is one epoch above the floor. The device
            // holds the former admin's state of the epoch above that, and
            // then the newcomer's states.
            pair.record(signedBy: formerAdmin.fingerprint, naming: named + [formerAdmin.fingerprint], epochsAhead: 2)
            for count in 1...(longRun + 8) {
                pair.record(signedBy: newcomer.fingerprint, naming: named)
                if count == arrivesAfter {
                    #expect(!pair.kept.stands(againstCreatorStateAt: joinedEpoch + 1, naming: kept, localSigner: me.fingerprint))
                    // The co-admin's state of the former admin's epoch.
                    let taken = pair.recordUnapplied(atEpoch: joinedEpoch + 2, signedBy: coAdmin.fingerprint, naming: named)
                    #expect(taken)
                }
                if count >= arrivesAfter {
                    await expectSameAnswers(pair, naming: named + [formerAdmin.fingerprint])
                    #expect(pair.kept.stands(againstCreatorStateAt: joinedEpoch + 1, naming: kept, localSigner: me.fingerprint))
                    #expect(!pair.kept.stands(againstCreatorStateAt: joinedEpoch + 1, naming: [creator.fingerprint], localSigner: me.fingerprint))
                    #expect(!pair.kept.stands(againstCreatorStateAt: joinedEpoch + 2, naming: kept, localSigner: me.fingerprint))
                }
            }
            // The step that the promotion stands next to is no longer kept
            // in full.
            #expect(pair.kept.steps.first.map { $0.epoch > joinedEpoch + 2 } == true)
        }

        @Test("A second signature on what the device already heard at an epoch whose state it holds adds nothing")
        func secondSignatureOnWhatWasHeardAtAnAppliedEpochAddsNothing() {
            let promotion = [creator, coAdmin, formerAdmin].map(\.fingerprint)
            let other = [creator, coAdmin, formerAdmin, newcomer].map(\.fingerprint)
            var record = GroupStore.StateLineage(floorEpoch: joinedEpoch)
            record.record(Step(epoch: joinedEpoch + 2, signer: newcomer.fingerprint, admins: other))
            let heard = Step(epoch: joinedEpoch + 2, signer: coAdmin.fingerprint, admins: promotion)
            let takenFirst = record.recordUnapplied(heard)
            #expect(takenFirst)
            let before = record
            // The same state again, the former admin's signature on the same
            // admins, and anyone's signature on the admins of the applied
            // state.
            let takenAgain = record.recordUnapplied(heard)
            let takenFromAnotherSigner = record.recordUnapplied(
                Step(epoch: joinedEpoch + 2, signer: formerAdmin.fingerprint, admins: Array(promotion.reversed()))
            )
            let takenCopyOfTheApplied = record.recordUnapplied(
                Step(epoch: joinedEpoch + 2, signer: formerAdmin.fingerprint, admins: other)
            )
            #expect(takenAgain)
            #expect(!takenFromAnotherSigner)
            #expect(!takenCopyOfTheApplied)
            #expect(record == before)

            // The same holds for the admins of a state that gave way there.
            var gaveWay = GroupStore.StateLineage(floorEpoch: joinedEpoch)
            gaveWay.record(Step(epoch: joinedEpoch + 2, signer: formerAdmin.fingerprint, admins: promotion))
            gaveWay.record(Step(epoch: joinedEpoch + 2, signer: formerAdmin.fingerprint, admins: other))
            let takenCopyOfTheOneThatGaveWay = gaveWay.recordUnapplied(heard)
            #expect(!takenCopyOfTheOneThatGaveWay)
            #expect(gaveWay.unappliedSteps?.map(\.signer) == [formerAdmin.fingerprint])

            // At an epoch that the device skipped it holds no state, and it
            // cannot tell which of two signers made what both sign.
            var skipped = GroupStore.StateLineage(floorEpoch: joinedEpoch)
            skipped.record(Step(epoch: joinedEpoch + 3, signer: newcomer.fingerprint, admins: other))
            let takenAtASkippedEpoch = [coAdmin, formerAdmin].map {
                skipped.recordUnapplied(Step(epoch: joinedEpoch + 2, signer: $0.fingerprint, admins: promotion))
            }
            #expect(takenAtASkippedEpoch == [true, true])
        }

        @Test("Of more late states than a record keeps, those of the lowest epochs go")
        func recordKeepsTheLateStatesOfTheHighestEpochs() {
            let admins = [creator, coAdmin, newcomer].map(\.fingerprint)
            let limit = UInt32(GroupStore.StateLineage.maxUnappliedSteps)
            var record = GroupStore.StateLineage(floorEpoch: joinedEpoch)
            record.record(Step(epoch: joinedEpoch + limit + 10, signer: newcomer.fingerprint, admins: admins))
            func lateState(ahead: UInt32) -> Step {
                Step(epoch: joinedEpoch + ahead, signer: coAdmin.fingerprint, admins: admins)
            }
            // They arrive from the highest epoch down. Once the record is
            // full, it has no use for a state of a lower epoch.
            for ahead in (1...(limit + 4)).reversed() {
                let taken = record.recordUnapplied(lateState(ahead: ahead))
                #expect(taken == (ahead > 4))
            }
            #expect(record.unappliedSteps?.count == Int(limit))
            #expect(record.unappliedSteps?.first?.epoch == joinedEpoch + 5)
            #expect(record.unappliedSteps?.last?.epoch == joinedEpoch + limit + 4)

            // One of a higher epoch takes the place of the lowest.
            let taken = record.recordUnapplied(lateState(ahead: limit + 5))
            #expect(taken)
            #expect(record.unappliedSteps?.count == Int(limit))
            #expect(record.unappliedSteps?.first?.epoch == joinedEpoch + 6)
            #expect(record.unappliedSteps?.last?.epoch == joinedEpoch + limit + 5)
        }

        @Test("Late states are stored with the record, and an earlier version reads the record without them")
        func lateStatesAreStoredWithTheRecord() throws {
            struct StoredRecord: Codable, Equatable {
                let floorEpoch: UInt32
                let steps: [Step]
            }
            let admins = [creator, coAdmin, newcomer].map(\.fingerprint)
            var record = GroupStore.StateLineage(floorEpoch: joinedEpoch)
            record.record(Step(epoch: joinedEpoch + 3, signer: newcomer.fingerprint, admins: admins))
            let taken = record.recordUnapplied(Step(epoch: joinedEpoch + 2, signer: coAdmin.fingerprint, admins: admins))
            #expect(taken)

            let saved = try JSONEncoder().encode(record)
            #expect(try JSONDecoder().decode(GroupStore.StateLineage.self, from: saved) == record)
            let savedKeys = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any]).keys
            #expect(Set(savedKeys) == ["floorEpoch", "steps", "unappliedSteps"])
            #expect(try JSONDecoder().decode(StoredRecord.self, from: saved) == StoredRecord(floorEpoch: joinedEpoch, steps: record.steps))

            // A creator state that the stored state stands against ends their
            // use, and the record is stored as before.
            record.raiseFloor(below: joinedEpoch + 2)
            let savedAfter = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any]).keys
            #expect(Set(savedAfter) == ["floorEpoch", "steps"])
        }

        /// The same numbers on every run, so that a failing sequence can be run
        /// again.
        private struct SeededNumbers: RandomNumberGenerator {
            private var state: UInt64

            init(seed: UInt64) { state = seed }

            mutating func next() -> UInt64 {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return z ^ (z >> 31)
            }
        }

        /// `named` after one or two of `admins` were given the role or lost it.
        /// At least one admin holds the role and at most three do, so that the
        /// admins that sign early are not among the latest signers.
        private func renamed(_ named: [String], from admins: [String], using numbers: inout SeededNumbers) -> [String] {
            var result = named
            for _ in 0..<Int.random(in: 1...2, using: &numbers) {
                guard let admin = admins.randomElement(using: &numbers) else { continue }
                if let index = result.firstIndex(of: admin) {
                    if result.count > 1 {
                        result.remove(at: index)
                    }
                } else {
                    if result.count == 3 {
                        result.removeFirst()
                    }
                    result.append(admin)
                }
            }
            return result
        }

        @Test("A long record answers like the complete one for mixed sequences of states", arguments: [UInt64](1...8))
        func longRecordOfMixedStatesAnswersLikeTheCompleteOne(seed: UInt64) async {
            await expectSameAnswersForMixedStates(seed: seed, changes: 110, withLateStates: false)
        }

        @Test(
            "A long record answers like the complete one for mixed sequences of states, some of which arrive too late to be applied",
            arguments: [UInt64](1...5)
        )
        func longRecordOfMixedStatesWithLateOnesAnswersLikeTheCompleteOne(seed: UInt64) async {
            await expectSameAnswersForMixedStates(seed: seed, changes: 90, withLateStates: true)
        }

        private func expectSameAnswersForMixedStates(seed: UInt64, changes: Int, withLateStates: Bool) async {
            var numbers = SeededNumbers(seed: seed)
            let admins = (1...8).map { "admin \($0)" }
            let local = admins[0]
            var pair = RecordPair(floorEpoch: UInt32.random(in: 0...3, using: &numbers), localSigner: local)
            // The admins that the stored state names.
            var named = [admins[1], admins[2]]
            var lastSigner: String?
            var lateStatesKept = 0
            for change in 0..<changes {
                switch Int.random(in: 0..<60, using: &numbers) {
                case 0:
                    // A creator state from the older part of the record. When
                    // the stored state stands against it, the device notes that.
                    let floor = pair.complete.floorEpoch
                    let epoch = UInt32.random(in: floor...(floor + (pair.complete.currentEpoch - floor) / 3 + 1), using: &numbers)
                    let creatorNames = admins.filter { _ in Bool.random(using: &numbers) }
                    if pair.complete.stands(againstCreatorStateAt: epoch, naming: creatorNames, localSigner: local) {
                        pair.raiseFloor(below: epoch)
                    }
                case 1, 2:
                    // An admin signs the stored state again with other admins.
                    // That leaves no step.
                    named = renamed(named, from: admins, using: &numbers)
                default:
                    // Most states come from an admin that the stored state
                    // names, a few from another one, and no admin signs two in
                    // a row when another one can. Some states change the
                    // admins, some take the place of the stored state at its
                    // epoch, and this device makes some of its own. With late
                    // states, some states skip an epoch, which a late state
                    // can then have.
                    let candidates = Int.random(in: 0..<10, using: &numbers) > 0 ? named : admins
                    let signer = candidates.filter { $0 != lastSigner }.randomElement(using: &numbers)
                        ?? candidates.randomElement(using: &numbers)
                        ?? local
                    lastSigner = signer
                    if Int.random(in: 0..<3, using: &numbers) == 0 {
                        named = renamed(named, from: admins, using: &numbers)
                    }
                    // The state that gives way at the stored epoch stays
                    // as one that was not applied, when the record has room.
                    let hasRoomForTheStateThatGivesWay = (pair.kept.unappliedSteps?.count ?? 0) < GroupStore.StateLineage.maxUnappliedSteps
                    let takesTheStoredEpoch = Int.random(in: 0..<6, using: &numbers) == 0 && hasRoomForTheStateThatGivesWay
                    let skipsAnEpoch = withLateStates && Int.random(in: 0..<3, using: &numbers) == 0
                    pair.record(
                        signedBy: signer == local && Bool.random(using: &numbers) ? nil : signer,
                        naming: named,
                        epochsAhead: takesTheStoredEpoch ? 0 : (skipsAnEpoch ? 2 : 1)
                    )
                }
                let hasRoomForLateStates = (pair.kept.unappliedSteps?.count ?? 0) < GroupStore.StateLineage.maxUnappliedSteps
                if withLateStates, hasRoomForLateStates, change % 2 == 1, pair.complete.currentEpoch > pair.complete.floorEpoch + 1 {
                    // A state of an earlier epoch or of the stored one
                    // arrives from another admin, naming any admins. Mostly
                    // it is of a recent epoch, and the device may have
                    // applied a state of that epoch.
                    let current = pair.complete.currentEpoch
                    let lowest = Bool.random(using: &numbers) ? max(pair.complete.floorEpoch + 1, current - min(current, 12)) : pair.complete.floorEpoch + 1
                    let epoch = UInt32.random(in: lowest...current, using: &numbers)
                    let signer = admins.dropFirst().randomElement(using: &numbers) ?? admins[1]
                    let lateNames = renamed(named, from: admins, using: &numbers)
                    if pair.recordUnapplied(atEpoch: epoch, signedBy: signer, naming: lateNames) {
                        lateStatesKept += 1
                    }
                }
                if change % 10 == 9 {
                    await expectSameAnswers(pair, naming: admins)
                }
            }
            if withLateStates {
                #expect(lateStatesKept >= 3, "only \(lateStatesKept) late states were kept")
            }
        }
    }
}
