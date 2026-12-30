//
// GroupSigningKeyRewriteTests.swift
// bitchatTests
//
// A group state carries the Ed25519 signing key of every member, and any
// admin may sign one. These tests check that an admin cannot use that to put
// a signing key of its own under another member's name: not to write as that
// member, and not to stay in control after the creator removed it. They also
// check that the creator can still correct a member's key.
//
// Every honest device here runs the app's own `ChatGroupCoordinator` and
// `GroupStore`, and hands over exactly the payloads they send. Only the
// payloads of the dishonest admin are built by hand, with real Ed25519 keys.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation
import Testing
@testable import bitchat

// MARK: - Doubles

/// A Noise identity with real keys, so fingerprints and signatures verify.
private struct Identity {
    let nickname: String
    let noisePublicKey: Data
    let signingPublicKey: Data
    let sign: (Data) -> Data?

    init(_ nickname: String) {
        let signingKey = Curve25519.Signing.PrivateKey()
        self.nickname = nickname
        noisePublicKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        signingPublicKey = signingKey.publicKey.rawRepresentation
        sign = { try? signingKey.signature(for: $0) }
    }

    /// The identity of a device whose own service holds the private keys.
    init(_ nickname: String, noisePublicKey: Data, signingPublicKey: Data) {
        self.nickname = nickname
        self.noisePublicKey = noisePublicKey
        self.signingPublicKey = signingPublicKey
        sign = { _ in nil }
    }

    /// The same person after its device made a new signing key.
    func withNewSigningKey() -> Identity {
        Identity(
            nickname,
            noisePublicKey: noisePublicKey,
            signingPublicKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        )
    }

    var fingerprint: String { noisePublicKey.sha256Fingerprint() }
    /// The short mesh peer ID, which is the start of the fingerprint.
    var peerID: PeerID { PeerID(str: String(fingerprint.prefix(16))) }
}

/// One device. It is in Bluetooth range of everyone, with an authenticated
/// Noise session to each, and it saw everyone's announce, so it holds each
/// person's real signing key itself.
@MainActor
private final class Device: ChatGroupContext {
    struct MeshSend {
        let payload: Data
        let isInvite: Bool
        let recipient: PeerID
    }

    let identity: Identity
    let groupStore = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
    private(set) lazy var coordinator = ChatGroupCoordinator(context: self)

    var nickname: String { identity.nickname }
    var myPeerID: PeerID { identity.peerID }
    var selectedPrivateChatPeer: PeerID?
    var isAppActive = true
    var isStealthMode = false

    var peers: [PeerID: Identity] = [:]
    /// Nostr keys this device maps to a person itself, as from a favorite.
    var ownNostrMappings: [String: String] = [:]
    /// The Nostr key behind each relay peer, as the inbound pipeline sets it.
    var nostrSenders: [PeerID: String] = [:]

    var meshSends: [MeshSend] = []
    private(set) var nostrMessageSends: [(payload: Data, pubkeyHex: String)] = []
    private(set) var broadcasts: [Data] = []
    private(set) var messages: [BitchatMessage] = []
    private(set) var systemMessages: [String] = []

    init(identity: Identity) {
        self.identity = identity
    }

    func myNoiseFingerprint() -> String { identity.fingerprint }
    func mySigningPublicKey() -> Data { identity.signingPublicKey }
    func signWithNoiseKey(_ data: Data) -> Data? { identity.sign(data) }

    func getPeerIDForNickname(_ nickname: String) -> PeerID? { peers.first { $0.value.nickname == nickname }?.key }
    func isPeerConnected(_ peerID: PeerID) -> Bool { peers[peerID] != nil }
    func peerNickname(for peerID: PeerID) -> String? { peers[peerID]?.nickname }
    func meshFingerprint(for peerID: PeerID) -> String? { peers[peerID]?.fingerprint }
    func senderNostrPubkeyHex(for peerID: PeerID) -> String? { nostrSenders[peerID] }
    func cryptoIdentity(for peerID: PeerID) -> (fingerprint: String, signingKey: Data)? {
        peers[peerID].map { ($0.fingerprint, $0.signingPublicKey) }
    }
    func connectedPeerID(forFingerprint fingerprint: String) -> PeerID? {
        peers.first { $0.value.fingerprint == fingerprint }?.key
    }
    func nostrPubkeyHex(forFingerprint fingerprint: String) -> String? { ownNostrMappings[fingerprint] }
    func knownSigningKey(forFingerprint fingerprint: String) -> Data? {
        peers.values.first { $0.fingerprint == fingerprint }?.signingPublicKey
    }
    func isFingerprintBlocked(_ fingerprint: String) -> Bool { false }
    func isNostrDMRelayConnected() -> Bool { true }

    func sendGroupInvitePayload(_ payload: Data, to peerID: PeerID) {
        meshSends.append(MeshSend(payload: payload, isInvite: true, recipient: peerID))
    }
    func sendGroupKeyUpdatePayload(_ payload: Data, to peerID: PeerID) {
        meshSends.append(MeshSend(payload: payload, isInvite: false, recipient: peerID))
    }
    func broadcastGroupMessagePayload(_ payload: Data) { broadcasts.append(payload) }
    func sendGroupMessageViaNostr(_ payload: Data, toPubkeyHex pubkeyHex: String) {
        nostrMessageSends.append((payload, pubkeyHex))
    }

    func privateMessages(for peerID: PeerID) -> [BitchatMessage] { messages }
    @discardableResult
    func appendPrivateMessage(_ message: BitchatMessage, to peerID: PeerID) -> Bool {
        messages.append(message)
        return true
    }
    func markPrivateChatUnread(_ peerID: PeerID) {}
    func cancelOutgoingMediaSends(forPeerID peerID: PeerID) {}
    func removePrivateChat(_ peerID: PeerID) {}
    func startPrivateChat(with peerID: PeerID) { selectedPrivateChatPeer = peerID }
    func endPrivateChat() { selectedPrivateChatPeer = nil }
    func addSystemMessage(_ content: String) { systemMessages.append(content) }
    func addLocalPrivateSystemMessage(_ content: String, to peerID: PeerID) { systemMessages.append(content) }
    func notifyPrivateMessage(from senderName: String, message: String, peerID: PeerID) {}
}

/// A group of four, built through the app's own create, invite and promote:
/// the creator, two co-admins, and an ordinary member. The creator later
/// removes `rogue` and keeps `keptAdmin`.
@MainActor
private final class Crew {
    let creator = Device(identity: Identity("creator"))
    let rogue = Device(identity: Identity("rogue admin"))
    let keptAdmin = Device(identity: Identity("kept admin"))
    let member: Identity
    /// Nil when the member's device is a real `ChatViewModel`.
    let memberDevice: Device?
    /// Hands a group state that arrived over the mesh to the member's device.
    private let deliverToMember: (_ payload: Data, _ isInvite: Bool, _ sender: PeerID) -> Void

    let groupID: Data
    var groupPeerID: PeerID { PeerID(groupID: groupID) }

    // What the rogue admin holds besides its own identity.
    /// The signing key it puts under the kept admin's name.
    let forgedSigningKey = Curve25519.Signing.PrivateKey()
    /// The Nostr identity it puts under the kept admin's name.
    let forgedNostr: NostrIdentity
    /// The group key it hands out before and after the removal.
    let keyBeforeRemoval = Data(repeating: 0x55, count: 32)
    let keyAfterRemoval = Data(repeating: 0x66, count: 32)
    /// The group as its own states have it. The app's store refuses these
    /// states, on its device too, so it keeps them apart.
    private var rogueGroup: BitchatGroup?
    /// The last state anyone sent it. After its removal this is the notice
    /// of that removal, which shows it the epoch and the roster.
    private(set) var lastStateSeenByRogue: GroupStatePayload?

    var devices: [Device] { [creator, rogue, keptAdmin] + (memberDevice.map { [$0] } ?? []) }

    init(
        member: Identity = Identity("member"),
        deliverToMember: ((_ payload: Data, _ isInvite: Bool, _ sender: PeerID) -> Void)? = nil
    ) throws {
        self.member = member
        forgedNostr = try NostrIdentity.generate()
        if let deliverToMember {
            memberDevice = nil
            self.deliverToMember = deliverToMember
        } else {
            let device = Device(identity: member)
            memberDevice = device
            self.deliverToMember = { payload, isInvite, sender in
                if isInvite {
                    device.coordinator.handleGroupInvitePayload(from: sender, payload: payload)
                } else {
                    device.coordinator.handleGroupKeyUpdatePayload(from: sender, payload: payload)
                }
            }
        }

        let everyone = [creator.identity, rogue.identity, keptAdmin.identity, member]
        for device in [creator, rogue, keptAdmin] + (memberDevice.map { [$0] } ?? []) {
            for other in everyone where other.fingerprint != device.identity.fingerprint {
                device.peers[other.peerID] = other
            }
        }

        guard case .success = creator.coordinator.createGroup(named: "trail crew") else {
            throw CrewError.setupFailed("create")
        }
        groupID = try #require(creator.groupStore.groups.first?.groupID)
        for invitee in [rogue.identity, keptAdmin.identity, member] {
            guard case .success = creator.coordinator.inviteMember(peerID: invitee.peerID, into: groupPeerID) else {
                throw CrewError.setupFailed("invite \(invitee.nickname)")
            }
            deliverMeshSends()
        }
        for admin in [rogue.identity, keptAdmin.identity] {
            guard creator.coordinator.promoteCoAdmin(fingerprint: admin.fingerprint, in: groupPeerID) else {
                throw CrewError.setupFailed("promote \(admin.nickname)")
            }
            deliverMeshSends()
        }
        let epochs = Set(devices.map { $0.groupStore.group(withID: groupID)?.epoch })
        guard epochs == [6] else { throw CrewError.setupFailed("epochs \(epochs)") }
    }

    enum CrewError: Error { case setupFailed(String) }

    /// The signing key that `device` has in its roster for `identity`.
    func storedSigningKey(of identity: Identity, on device: Device) -> Data? {
        device.groupStore.group(withID: groupID)?.members.first { $0.fingerprint == identity.fingerprint }?.signingKey
    }

    /// Puts the forged entry into the stored roster of `device`. That is what
    /// it has when the rogue admin invited it with a false roster, or when it
    /// took the rogue admin's state before the app refused such a change.
    func storeTheForgedEntry(on device: Device) throws {
        let members = try #require(device.groupStore.group(withID: groupID)?.members)
        let forged = members.map { $0.fingerprint == forgedEntry.fingerprint ? forgedEntry : $0 }
        #expect(device.groupStore.updateRoster(groupID: groupID, members: forged) != nil)
    }

    /// Delivers what the devices sent over their Noise sessions, and what
    /// that makes the receivers send in turn.
    func deliverMeshSends() {
        while let sender = devices.first(where: { !$0.meshSends.isEmpty }) {
            let send = sender.meshSends.removeFirst()
            deliver(send.payload, isInvite: send.isInvite, from: sender.identity.peerID, to: send.recipient)
        }
    }

    private func deliver(_ payload: Data, isInvite: Bool, from sender: PeerID, to recipient: PeerID) {
        if recipient == rogue.identity.peerID, let state = GroupStatePayload.decode(payload) {
            lastStateSeenByRogue = state
        }
        if recipient == member.peerID {
            deliverToMember(payload, isInvite, sender)
        } else if let device = devices.first(where: { $0.identity.peerID == recipient }) {
            if isInvite {
                device.coordinator.handleGroupInvitePayload(from: sender, payload: payload)
            } else {
                device.coordinator.handleGroupKeyUpdatePayload(from: sender, payload: payload)
            }
        }
    }

    /// The kept admin's roster entry with the rogue admin's keys in it.
    var forgedEntry: GroupMember {
        GroupMember(
            fingerprint: keptAdmin.identity.fingerprint,
            signingKey: forgedSigningKey.publicKey.rawRepresentation,
            nickname: keptAdmin.identity.nickname,
            nostrPubkeyHex: forgedNostr.publicKeyHex.lowercased()
        )
    }

    /// Step 1. Still an admin, the rogue admin signs a state in its own name
    /// that differs in one entry, and sends it to everyone over the mesh.
    func rogueRewritesTheKeptAdminsKey() throws {
        try rogueSends { group in
            group.members = group.members.map { $0.fingerprint == forgedEntry.fingerprint ? forgedEntry : $0 }
        }
    }

    /// The rogue admin changes the group it holds and sends the result to
    /// everyone but `skipping`, signed in its own name.
    func rogueSends(skipping: Set<PeerID> = [], _ change: (inout BitchatGroup) -> Void) throws {
        var group = try #require(rogueGroup ?? rogue.groupStore.group(withID: groupID))
        group.epoch += 1
        change(&group)
        rogueGroup = group
        let payload = try #require(GroupStatePayload.makeSigned(
            group: group,
            key: keyBeforeRemoval,
            signerFingerprint: rogue.identity.fingerprint,
            sign: rogue.identity.sign
        )?.encode())
        for recipient in [creator.identity, keptAdmin.identity, member] where !skipping.contains(recipient.peerID) {
            deliver(payload, isInvite: false, from: rogue.identity.peerID, to: recipient.peerID)
        }
    }

    /// Step 2. The creator removes the rogue admin in the app. Returns the
    /// group key that the creator's device made for the group without it.
    func creatorRemovesTheRogueAdmin() throws -> Data {
        guard case .success = creator.coordinator.removeMember(
            fingerprint: rogue.identity.fingerprint,
            from: groupPeerID
        ) else { throw CrewError.setupFailed("remove") }
        deliverMeshSends()
        let group = try #require(creator.groupStore.group(withID: groupID))
        #expect(!group.isMember(fingerprint: rogue.identity.fingerprint))
        return try #require(creator.groupStore.key(forGroupID: groupID))
    }

    /// Step 3. A state one epoch above the last one the rogue admin saw,
    /// signed in the kept admin's name with the forged signing key.
    func stateSignedAsTheKeptAdmin(puttingItselfBack: Bool) throws -> Data {
        let seen = try #require(lastStateSeenByRogue)
        var group = seen.asGroup
        group.epoch += 1
        group.members.removeAll { $0.fingerprint == forgedEntry.fingerprint }
        group.members.append(forgedEntry)
        if !group.isAdmin(fingerprint: forgedEntry.fingerprint) {
            group.adminFingerprints.append(forgedEntry.fingerprint)
        }
        if puttingItselfBack, !group.isMember(fingerprint: rogue.identity.fingerprint) {
            group.members.append(GroupMember(
                fingerprint: rogue.identity.fingerprint,
                signingKey: rogue.identity.signingPublicKey,
                nickname: rogue.identity.nickname
            ))
            group.adminFingerprints.append(rogue.identity.fingerprint)
        }
        return try #require(GroupStatePayload.makeSigned(
            group: group,
            key: keyAfterRemoval,
            signerFingerprint: keptAdmin.identity.fingerprint,
            sign: { try? self.forgedSigningKey.signature(for: $0) }
        )?.encode())
    }

    /// Sends that state over Nostr, from the key the forged entry names.
    func rogueReturns(to devices: [Device], puttingItselfBack: Bool = true) throws {
        let payload = try stateSignedAsTheKeptAdmin(puttingItselfBack: puttingItselfBack)
        let relayPeer = PeerID(nostr_: forgedNostr.publicKeyHex)
        for device in devices {
            device.nostrSenders[relayPeer] = forgedNostr.publicKeyHex
            device.coordinator.handleGroupKeyUpdatePayload(from: relayPeer, payload: payload)
        }
    }

    /// A group message in the kept admin's name, signed with the forged key
    /// and sealed with the group key that `device` has.
    func messageAsTheKeptAdmin(_ content: String, to device: Device, provesNostrKey: Bool = false) throws -> Data {
        let epoch = try #require(device.groupStore.group(withID: groupID)?.epoch)
        let groupKey = try #require(device.groupStore.key(forGroupID: groupID))
        let publicKey = forgedSigningKey.publicKey.rawRepresentation
        let sign: (Data) -> Data? = { try? self.forgedSigningKey.signature(for: $0) }
        let proof = GroupCrypto.makeSignedNostrBinding(
            senderSigningKey: publicKey,
            nostrIdentity: forgedNostr,
            signWithEd25519: sign
        )
        #expect(proof != nil)
        return try GroupCrypto.sealMessage(
            content: content,
            messageID: UUID().uuidString,
            senderNickname: keptAdmin.identity.nickname,
            senderSigningKey: publicKey,
            senderNostrBinding: provesNostrKey ? proof : nil,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
            groupID: groupID,
            epoch: epoch,
            key: groupKey,
            sign: sign
        )
    }
}

// MARK: - Tests

@Suite("A group admin cannot put its own signing key under another member's name")
@MainActor
struct GroupSigningKeyRewriteTests {

    /// The group stands where the creator's removal left it.
    private func expectRemovalStands(
        in crew: Crew,
        on store: GroupStore,
        key: Data,
        _ whose: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let group = store.group(withID: crew.groupID)
        #expect(store.key(forGroupID: crew.groupID) == key, "\(whose): group key", sourceLocation: sourceLocation)
        #expect(
            group?.isMember(fingerprint: crew.rogue.identity.fingerprint) == false,
            "\(whose): removed admin is out",
            sourceLocation: sourceLocation
        )
        #expect(
            group?.isAdmin(fingerprint: crew.rogue.identity.fingerprint) == false,
            "\(whose): removed admin has no role",
            sourceLocation: sourceLocation
        )
    }

    // MARK: Without a rewrite

    @Test("Without the rewrite, the removed admin cannot sign as the kept admin")
    func withoutTheRewriteTheRemovedAdminIsRefused() throws {
        let crew = try Crew()
        let memberDevice = try #require(crew.memberDevice)
        let creatorsKey = try crew.creatorRemovesTheRogueAdmin()

        try crew.rogueReturns(to: [crew.creator, memberDevice])

        expectRemovalStands(in: crew, on: crew.creator.groupStore, key: creatorsKey, "creator")
        expectRemovalStands(in: crew, on: memberDevice.groupStore, key: creatorsKey, "member")
    }

    @Test("Without the rewrite, the kept admin still changes the group and is heard")
    func withoutTheRewriteTheKeptAdminStillActs() throws {
        let crew = try Crew()
        let memberDevice = try #require(crew.memberDevice)
        _ = try crew.creatorRemovesTheRogueAdmin()

        #expect(crew.keptAdmin.coordinator.promoteCoAdmin(fingerprint: crew.member.fingerprint, in: crew.groupPeerID))
        crew.deliverMeshSends()
        for device in [crew.creator, memberDevice] {
            #expect(device.groupStore.group(withID: crew.groupID)?.isAdmin(fingerprint: crew.member.fingerprint) == true)
        }

        crew.keptAdmin.coordinator.sendGroupMessage("at the hut", to: crew.groupPeerID)
        memberDevice.coordinator.handleGroupMessagePayload(try #require(crew.keptAdmin.broadcasts.last), timestamp: Date())
        #expect(memberDevice.messages.map(\.content) == ["at the hut"])
    }

    // MARK: The rewrite itself

    @Test("No device takes another signing key for a member from an admin's state")
    func signingKeyOfAMemberStays() throws {
        let crew = try Crew()
        let memberDevice = try #require(crew.memberDevice)

        try crew.rogueRewritesTheKeptAdminsKey()

        for device in [crew.creator, crew.keptAdmin, memberDevice] {
            #expect(
                crew.storedSigningKey(of: crew.keptAdmin.identity, on: device) == crew.keptAdmin.identity.signingPublicKey,
                "\(device.nickname)"
            )
            #expect(device.groupStore.group(withID: crew.groupID)?.epoch == 6, "\(device.nickname)")
        }
    }

    @Test("An admin cannot give a member's signing key to someone else")
    func signingKeyOfAMemberGoesToNobodyElse() throws {
        let crew = try Crew()
        let memberDevice = try #require(crew.memberDevice)
        let creatorsKey = try #require(crew.creator.groupStore.key(forGroupID: crew.groupID))

        try crew.rogueSends { group in
            group.members = group.members.map { $0.fingerprint == crew.forgedEntry.fingerprint ? crew.forgedEntry : $0 }
            group.members.append(GroupMember(
                fingerprint: Identity("newcomer").fingerprint,
                signingKey: crew.keptAdmin.identity.signingPublicKey,
                nickname: "newcomer"
            ))
        }

        for device in [crew.creator, crew.keptAdmin, memberDevice] {
            #expect(device.groupStore.group(withID: crew.groupID)?.epoch == 6, "\(device.nickname)")
            #expect(device.groupStore.key(forGroupID: crew.groupID) == creatorsKey, "\(device.nickname)")
        }
    }

    @Test("An admin cannot write a message in another member's name")
    func adminCannotWriteAsAnotherMember() throws {
        let crew = try Crew()
        let memberDevice = try #require(crew.memberDevice)
        try crew.rogueRewritesTheKeptAdminsKey()

        memberDevice.coordinator.handleGroupMessagePayload(
            try crew.messageAsTheKeptAdmin("meet me at the bridge", to: memberDevice),
            timestamp: Date()
        )

        let shown = memberDevice.messages.map { "\($0.sender) (\($0.senderPeerID?.id ?? "?")): \($0.content)" }
        #expect(shown.isEmpty)
    }

    @Test("The member whose key was rewritten is still heard, and still an admin in fact")
    func memberWithARewrittenKeyIsStillHeard() throws {
        let crew = try Crew()
        let memberDevice = try #require(crew.memberDevice)
        try crew.rogueRewritesTheKeptAdminsKey()
        crew.deliverMeshSends()

        crew.keptAdmin.coordinator.sendGroupMessage("where is everyone?", to: crew.groupPeerID)
        memberDevice.coordinator.handleGroupMessagePayload(try #require(crew.keptAdmin.broadcasts.last), timestamp: Date())
        #expect(memberDevice.messages.map(\.content) == ["where is everyone?"])

        #expect(crew.keptAdmin.coordinator.promoteCoAdmin(fingerprint: crew.member.fingerprint, in: crew.groupPeerID))
        crew.deliverMeshSends()
        #expect(crew.creator.groupStore.group(withID: crew.groupID)?.isAdmin(fingerprint: crew.member.fingerprint) == true)
    }

    // MARK: After the removal

    @Test("The removed admin does not come back in the kept admin's name")
    func removedAdminDoesNotComeBack() throws {
        let crew = try Crew()
        let memberDevice = try #require(crew.memberDevice)
        try crew.rogueRewritesTheKeptAdminsKey()
        let creatorsKey = try crew.creatorRemovesTheRogueAdmin()
        expectRemovalStands(in: crew, on: memberDevice.groupStore, key: creatorsKey, "member, before the return")

        try crew.rogueReturns(to: [crew.creator, memberDevice])

        expectRemovalStands(in: crew, on: crew.creator.groupStore, key: creatorsKey, "creator")
        expectRemovalStands(in: crew, on: memberDevice.groupStore, key: creatorsKey, "member")
    }

    @Test("The removed admin cannot read what members write after its removal")
    func removedAdminCannotReadLaterMessages() throws {
        let crew = try Crew()
        let memberDevice = try #require(crew.memberDevice)
        try crew.rogueRewritesTheKeptAdminsKey()
        _ = try crew.creatorRemovesTheRogueAdmin()

        // It stays off the roster: the group looks as the creator left it.
        try crew.rogueReturns(to: [crew.creator, memberDevice], puttingItselfBack: false)
        let group = try #require(memberDevice.groupStore.group(withID: crew.groupID))
        #expect(!group.isMember(fingerprint: crew.rogue.identity.fingerprint))

        memberDevice.coordinator.sendGroupMessage("the rogue is gone, new plan", to: crew.groupPeerID)

        // What the member's device sends over Nostr to the key in the forged
        // entry, opened with the key the removed admin chose.
        let read = memberDevice.nostrMessageSends
            .filter { $0.pubkeyHex.lowercased() == crew.forgedNostr.publicKeyHex.lowercased() }
            .compactMap { GroupMessageEnvelope.decode($0.payload) }
            .compactMap { try? GroupCrypto.openMessage($0, key: crew.keyAfterRemoval).content }
        #expect(read.isEmpty)

        // The same for a Crew Radar pin, which carries exact coordinates.
        let sendsBefore = memberDevice.nostrMessageSends.count
        memberDevice.coordinator.sendCrewLocationBeacon(
            CrewLocationBeacon(latitude: 48.2082, longitude: 16.3738),
            to: crew.groupPeerID
        )
        let pins = memberDevice.nostrMessageSends.dropFirst(sendsBefore)
            .filter { $0.pubkeyHex.lowercased() == crew.forgedNostr.publicKeyHex.lowercased() }
            .compactMap { GroupMessageEnvelope.decode($0.payload) }
            .compactMap { try? GroupCrypto.openMessage($0, key: crew.keyAfterRemoval).crewLocation }
        #expect(pins.isEmpty)
    }

    @Test("A later change by the creator takes the group back for good")
    func laterChangeByTheCreatorEndsIt() throws {
        let crew = try Crew()
        let memberDevice = try #require(crew.memberDevice)
        try crew.rogueRewritesTheKeptAdminsKey()
        _ = try crew.creatorRemovesTheRogueAdmin()
        try crew.rogueReturns(to: [crew.creator, memberDevice], puttingItselfBack: false)

        // The creator changes the group again. The removed admin does not see
        // that state and does not have to: from the notice of its removal it
        // signs far enough ahead, as a device takes up to 1,024 epochs.
        #expect(crew.creator.coordinator.promoteCoAdmin(fingerprint: crew.member.fingerprint, in: crew.groupPeerID))
        crew.deliverMeshSends()
        let creatorsKey = try #require(crew.creator.groupStore.key(forGroupID: crew.groupID))
        #expect(memberDevice.groupStore.key(forGroupID: crew.groupID) == creatorsKey)
        var answer = try #require(crew.lastStateSeenByRogue).asGroup
        answer.epoch += 100
        let payload = try #require(GroupStatePayload.makeSigned(
            group: answer,
            key: crew.keyAfterRemoval,
            signerFingerprint: crew.keptAdmin.identity.fingerprint,
            sign: { try? crew.forgedSigningKey.signature(for: $0) }
        )?.encode())
        let relayPeer = PeerID(nostr_: crew.forgedNostr.publicKeyHex)
        for device in [crew.creator, memberDevice] {
            device.coordinator.handleGroupKeyUpdatePayload(from: relayPeer, payload: payload)
        }

        expectRemovalStands(in: crew, on: crew.creator.groupStore, key: creatorsKey, "creator")
        expectRemovalStands(in: crew, on: memberDevice.groupStore, key: creatorsKey, "member")
    }

    @Test("Removing the kept admin too, and inviting it again, ends it")
    func removingTheKeptAdminTooEndsIt() throws {
        let crew = try Crew()
        let memberDevice = try #require(crew.memberDevice)
        try crew.rogueRewritesTheKeptAdminsKey()
        _ = try crew.creatorRemovesTheRogueAdmin()
        let keptAdmin = crew.keptAdmin.identity

        guard case .success = crew.creator.coordinator.removeMember(
            fingerprint: keptAdmin.fingerprint,
            from: crew.groupPeerID
        ) else {
            Issue.record("Removing the kept admin failed")
            return
        }
        crew.deliverMeshSends()
        guard case .success = crew.creator.coordinator.inviteMember(peerID: keptAdmin.peerID, into: crew.groupPeerID) else {
            Issue.record("Inviting the kept admin again failed")
            return
        }
        #expect(crew.creator.coordinator.promoteCoAdmin(fingerprint: keptAdmin.fingerprint, in: crew.groupPeerID))
        crew.deliverMeshSends()
        let creatorsKey = try #require(crew.creator.groupStore.key(forGroupID: crew.groupID))

        var forged = try #require(crew.creator.groupStore.group(withID: crew.groupID))
        forged.epoch += 1
        forged.members = forged.members.map { $0.fingerprint == keptAdmin.fingerprint ? crew.forgedEntry : $0 }
        let payload = try #require(GroupStatePayload.makeSigned(
            group: forged,
            key: crew.keyAfterRemoval,
            signerFingerprint: keptAdmin.fingerprint,
            sign: { try? crew.forgedSigningKey.signature(for: $0) }
        )?.encode())
        let relayPeer = PeerID(nostr_: crew.forgedNostr.publicKeyHex)
        for device in [crew.creator, memberDevice] {
            device.nostrSenders[relayPeer] = crew.forgedNostr.publicKeyHex
            device.coordinator.handleGroupKeyUpdatePayload(from: relayPeer, payload: payload)
        }

        expectRemovalStands(in: crew, on: crew.creator.groupStore, key: creatorsKey, "creator")
        expectRemovalStands(in: crew, on: memberDevice.groupStore, key: creatorsKey, "member")
    }

    @Test("Taking the kept admin out and putting it back under another key does not help either")
    func takingOutAndPuttingBackDoesNotHelp() throws {
        let crew = try Crew()
        let memberDevice = try #require(crew.memberDevice)
        let keptAdmin = crew.keptAdmin.identity
        // Each of the two states changes no signing key of a stored member.
        // The kept admin's own device gets neither, so it shows no notice.
        try crew.rogueSends(skipping: [keptAdmin.peerID]) { group in
            group.members.removeAll { $0.fingerprint == keptAdmin.fingerprint }
            group.adminFingerprints.removeAll { $0 == keptAdmin.fingerprint }
        }
        try crew.rogueSends(skipping: [keptAdmin.peerID]) { group in
            group.members.append(crew.forgedEntry)
            group.adminFingerprints.append(keptAdmin.fingerprint)
        }
        for device in [crew.creator, memberDevice] {
            #expect(device.groupStore.group(withID: crew.groupID)?.epoch == 7, "\(device.nickname)")
            #expect(crew.storedSigningKey(of: keptAdmin, on: device) == nil, "\(device.nickname)")
        }
        let creatorsKey = try crew.creatorRemovesTheRogueAdmin()

        try crew.rogueReturns(to: [crew.creator, memberDevice])

        expectRemovalStands(in: crew, on: crew.creator.groupStore, key: creatorsKey, "creator")
        expectRemovalStands(in: crew, on: memberDevice.groupStore, key: creatorsKey, "member")
    }

    // MARK: Signing keys that may change

    @Test("A person whom an admin invites gets the signing key from that admin's state")
    func newMemberComesWithTheAdminsKey() throws {
        let crew = try Crew()
        let memberDevice = try #require(crew.memberDevice)
        let newcomer = Identity("newcomer")
        crew.keptAdmin.peers[newcomer.peerID] = newcomer

        guard case .success = crew.keptAdmin.coordinator.inviteMember(peerID: newcomer.peerID, into: crew.groupPeerID) else {
            Issue.record("Inviting the newcomer failed")
            return
        }
        crew.deliverMeshSends()

        for device in [crew.creator, memberDevice] {
            #expect(crew.storedSigningKey(of: newcomer, on: device) == newcomer.signingPublicKey, "\(device.nickname)")
        }
    }

    @Test("The creator's next change corrects a false key that an admin gave a device")
    func creatorCorrectsAFalseKey() throws {
        let crew = try Crew()
        let memberDevice = try #require(crew.memberDevice)
        let keptAdmin = crew.keptAdmin.identity
        try crew.storeTheForgedEntry(on: memberDevice)

        let creatorsKey = try crew.creatorRemovesTheRogueAdmin()
        #expect(crew.storedSigningKey(of: keptAdmin, on: memberDevice) == keptAdmin.signingPublicKey)
        expectRemovalStands(in: crew, on: memberDevice.groupStore, key: creatorsKey, "member, before the return")

        try crew.rogueReturns(to: [memberDevice])
        expectRemovalStands(in: crew, on: memberDevice.groupStore, key: creatorsKey, "member")
    }

    @Test("The creator can invite a former member under a new signing key", arguments: [false, true])
    func creatorInvitesAFormerMemberUnderANewKey(memberMissesTheRemoval: Bool) throws {
        let crew = try Crew()
        let memberDevice = try #require(crew.memberDevice)
        let former = crew.keptAdmin.identity
        guard case .success = crew.creator.coordinator.removeMember(
            fingerprint: former.fingerprint,
            from: crew.groupPeerID
        ) else {
            Issue.record("Removing the member failed")
            return
        }
        if memberMissesTheRemoval {
            crew.creator.meshSends.removeAll { $0.recipient == crew.member.peerID }
        }
        crew.deliverMeshSends()

        let returning = former.withNewSigningKey()
        crew.creator.peers[former.peerID] = returning
        guard case .success = crew.creator.coordinator.inviteMember(peerID: former.peerID, into: crew.groupPeerID) else {
            Issue.record("Inviting the former member failed")
            return
        }
        crew.deliverMeshSends()

        for device in [crew.creator, memberDevice] {
            #expect(crew.storedSigningKey(of: former, on: device) == returning.signingPublicKey, "\(device.nickname)")
            #expect(device.groupStore.group(withID: crew.groupID)?.epoch == 8, "\(device.nickname)")
        }
    }

    @Test("Another admin's invite of a former member under a new signing key fails before it is stored")
    func adminCannotInviteAFormerMemberUnderANewKey() throws {
        let crew = try Crew()
        let memberDevice = try #require(crew.memberDevice)
        let former = crew.rogue.identity
        let creatorsKey = try crew.creatorRemovesTheRogueAdmin()

        crew.keptAdmin.peers[former.peerID] = former.withNewSigningKey()
        if case .success = crew.keptAdmin.coordinator.inviteMember(peerID: former.peerID, into: crew.groupPeerID) {
            Issue.record("The invite went out")
        }
        crew.deliverMeshSends()

        // The other devices would refuse that state, so the admin's own device
        // must not move to it either.
        for device in [crew.creator, crew.keptAdmin, memberDevice] {
            expectRemovalStands(in: crew, on: device.groupStore, key: creatorsKey, device.nickname)
        }
    }

    @Test("Inviting a person who gives another member's signing key fails before it is stored")
    func invitingUnderAnotherMembersKeyFails() throws {
        let crew = try Crew()
        let memberDevice = try #require(crew.memberDevice)
        let creatorsKey = try #require(crew.creator.groupStore.key(forGroupID: crew.groupID))
        let copycat = Identity(
            "copycat",
            noisePublicKey: Identity("copycat").noisePublicKey,
            signingPublicKey: crew.keptAdmin.identity.signingPublicKey
        )
        crew.creator.peers[copycat.peerID] = copycat

        if case .success = crew.creator.coordinator.inviteMember(peerID: copycat.peerID, into: crew.groupPeerID) {
            Issue.record("The invite went out")
        }
        crew.deliverMeshSends()

        // Nobody can decode a roster that has a signing key twice. If the
        // creator stored it, no later change of the creator would arrive.
        for device in [crew.creator, crew.keptAdmin, memberDevice] {
            #expect(device.groupStore.group(withID: crew.groupID)?.epoch == 6, "\(device.nickname)")
            #expect(device.groupStore.key(forGroupID: crew.groupID) == creatorsKey, "\(device.nickname)")
        }
    }

    // MARK: What the devices know about the kept admin's Nostr key

    struct Knowledge: Sendable, CustomTestStringConvertible {
        /// The creator's device maps the kept admin to its real Nostr key.
        let creatorKnows: Bool
        /// The member's device does.
        let memberKnows: Bool
        /// Before the removal, the rogue admin also posts a group message
        /// that proves its Nostr key with the forged signing key.
        let postsProof: Bool

        var testDescription: String {
            "creator \(creatorKnows ? "knows" : "does not know") the Nostr key, "
                + "member \(memberKnows ? "knows" : "does not know") it, \(postsProof ? "with" : "without") a proof"
        }

        static let all: [Knowledge] = [false, true].flatMap { creator in
            [false, true].flatMap { member in
                [false, true].map { Knowledge(creatorKnows: creator, memberKnows: member, postsProof: $0) }
            }
        }
    }

    @Test("The removal stands, whoever knows the kept admin's Nostr key", arguments: Knowledge.all)
    func removalStandsWhoeverKnowsTheNostrKey(knowledge: Knowledge) throws {
        let crew = try Crew()
        let memberDevice = try #require(crew.memberDevice)
        let realNostrKey = try NostrIdentity.generate().publicKeyHex.lowercased()
        if knowledge.creatorKnows { crew.creator.ownNostrMappings[crew.keptAdmin.identity.fingerprint] = realNostrKey }
        if knowledge.memberKnows { memberDevice.ownNostrMappings[crew.keptAdmin.identity.fingerprint] = realNostrKey }

        try crew.rogueRewritesTheKeptAdminsKey()
        if knowledge.postsProof {
            for device in [crew.creator, memberDevice] {
                let proof = try crew.messageAsTheKeptAdmin("hi", to: device, provesNostrKey: true)
                device.coordinator.handleGroupMessagePayload(proof, timestamp: Date())
            }
        }
        let creatorsKey = try crew.creatorRemovesTheRogueAdmin()

        try crew.rogueReturns(to: [crew.creator, memberDevice])

        expectRemovalStands(in: crew, on: crew.creator.groupStore, key: creatorsKey, "creator")
        expectRemovalStands(in: crew, on: memberDevice.groupStore, key: creatorsKey, "member")
    }

    // MARK: The app itself, over a real gift wrap

    @Test("The app refuses the removed admin's state from a real Nostr gift wrap")
    func appRefusesTheReturnOverNostr() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let suiteName = "group-signing-key-tests-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let keychain = MockKeychain()
            let identityManager = SecureIdentityStateManager(keychain)
            let transport = MockTransport()
            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                identityManager: identityManager,
                transport: transport,
                locationManager: LocationChannelManager(storage: defaults),
                userDefaults: defaults,
                panicNetworkLifecycle: .noop
            )
            let me = Identity(
                "member",
                noisePublicKey: transport.noiseStaticPublicKeyData(),
                signingPublicKey: transport.noiseSigningPublicKeyData()
            )
            #expect(me.fingerprint == viewModel.myNoiseFingerprint())

            // The creator's device learns the member from its announce, and
            // the first invite reaches the app once its sessions are known.
            var early: [(Data, Bool, PeerID)] = []
            var isReady = false
            let receive: (Data, Bool, PeerID) -> Void = { payload, isInvite, sender in
                guard isReady else {
                    early.append((payload, isInvite, sender))
                    return
                }
                if isInvite {
                    viewModel.groupCoordinator.handleGroupInvitePayload(from: sender, payload: payload)
                } else {
                    viewModel.groupCoordinator.handleGroupKeyUpdatePayload(from: sender, payload: payload)
                }
            }
            let crew = try Crew(member: me, deliverToMember: receive)
            // The app has a session with each admin, and its identity store
            // holds each one's real signing key.
            for peer in [crew.creator.identity, crew.rogue.identity, crew.keptAdmin.identity] {
                transport.peerFingerprints[peer.peerID] = peer.fingerprint
                identityManager.upsertCryptographicIdentity(
                    fingerprint: peer.fingerprint,
                    noisePublicKey: peer.noisePublicKey,
                    signingPublicKey: peer.signingPublicKey,
                    claimedNickname: peer.nickname
                )
                #expect(viewModel.knownSigningKey(forFingerprint: peer.fingerprint) == peer.signingPublicKey)
            }
            isReady = true
            for (payload, isInvite, sender) in early { receive(payload, isInvite, sender) }
            #expect(viewModel.groupStore.group(withID: crew.groupID)?.epoch == 6)

            try crew.rogueRewritesTheKeptAdminsKey()
            let creatorsKey = try crew.creatorRemovesTheRogueAdmin()
            expectRemovalStands(in: crew, on: viewModel.groupStore, key: creatorsKey, "app, before the return")

            let content = try #require(NostrEmbeddedBitChat.encodeGroupStateForNostr(
                type: .groupKeyUpdate,
                payload: try crew.stateSignedAsTheKeptAdmin(puttingItselfBack: true),
                recipientPeerID: me.peerID,
                senderPeerID: crew.keptAdmin.identity.peerID
            ))
            let giftWrap = try NostrProtocol.createPrivateMessage(
                content: content,
                recipientPubkey: try #require(viewModel.currentNostrIdentity()).publicKeyHex,
                senderIdentity: crew.forgedNostr
            )
            await viewModel.nostrCoordinator.inbound.processNostrMessage(giftWrap)

            expectRemovalStands(in: crew, on: viewModel.groupStore, key: creatorsKey, "app")
        }
    }
}
