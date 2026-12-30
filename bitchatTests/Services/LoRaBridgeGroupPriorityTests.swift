//
// LoRaBridgeGroupPriorityTests.swift
// bitchatTests
//
// Which group packets the LoRa bridge sends first. The packet type is a byte
// any sender can write, so it earns no airtime priority by itself. These tests
// run the real `LoRaBridgeService` queue against a recording backend: no radio.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation
import Testing
@testable import bitchat

// MARK: - Bridge under test

@MainActor
private final class RecordingLoRaBackend: LoRaRadioBackend {
    var onDiscoveredDevice: (@MainActor (LoRaHardwareDevice) -> Void)?
    var onConnectionStateChanged: (@MainActor (LoRaConnectionState) -> Void)?
    var onReceivedAirPayload: (@MainActor (Data, LoRaRadioProtocol) -> Void)?

    private(set) var sentChunks: [Data] = []

    func startScanning() {}
    func stopScanning() {}

    func connect(deviceID: String) {
        let device = LoRaHardwareDevice(id: deviceID, name: "test radio", radioProtocol: .rnodeKISS, rssi: -60)
        onConnectionStateChanged?(.connected(device: device))
    }

    func disconnect() {
        onConnectionStateChanged?(.disconnected)
    }

    @discardableResult
    func transmitAirPayload(_ chunkBytes: Data, packetID: UInt32, protocolUsed: LoRaRadioProtocol) -> Bool {
        sentChunks.append(chunkBytes)
        return true
    }
}

@MainActor
private final class TestClock {
    var now = Date(timeIntervalSince1970: 1_765_000_000)
}

private let startOfTestMs: UInt64 = 1_765_000_000_000

/// A connected LongFast bridge whose six frames for this minute are already
/// sent, so every packet offered next waits in the queue.
@MainActor
private struct QueuedBridge {
    let bridge: LoRaBridgeService
    private let backend: RecordingLoRaBackend
    private let clock: TestClock
    private let framesAlreadySent: Int

    init() {
        let suite = "chat.bitchat.lora-priority.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let backend = RecordingLoRaBackend()
        let clock = TestClock()
        let bridge = LoRaBridgeService(backend: backend, now: { clock.now }, userDefaults: defaults)
        bridge.scheduleDrain = { _, _ in } // tests open the next window by hand
        bridge.setEnabled(true)
        bridge.setRegionPreset(.longFast)
        bridge.connectToRadio(deviceID: "radio")

        let budget = LoRaRegionPreset.longFast.maxFramesPerMinute
        for index in 0..<budget {
            let filler = makePacket(.message, payload: Data("filler-\(index)".utf8), timestamp: startOfTestMs + UInt64(index))
            #expect(bridge.enqueueForLoRaBridge(filler))
        }
        #expect(backend.sentChunks.count == budget)
        #expect(bridge.pendingOutboundCount == 0)

        self.bridge = bridge
        self.backend = backend
        self.clock = clock
        self.framesAlreadySent = backend.sentChunks.count
    }

    /// Offers a packet a moment after the previous one, so queue order never
    /// rests on two equal enqueue times.
    @discardableResult
    func offer(_ packet: BitchatPacket) -> Bool {
        clock.now += 0.001
        return bridge.enqueueForLoRaBridge(packet)
    }

    /// Offers twice as many packets as the queue holds. Each only claims the
    /// group type: a well-formed envelope for a group this device does not hold.
    func floodWithClaimedGroupPackets() throws {
        for index in 0..<(2 * LoRaBridgeService.Limits.maxPendingOutboundPackets) {
            let seed = UInt8(index + 1)
            offer(makePacket(
                .groupMessage,
                payload: try unreadableGroupPayload(seed),
                sender: seed,
                timestamp: startOfTestMs + 1_000 + UInt64(index)
            ))
        }
        #expect(bridge.pendingOutboundCount == LoRaBridgeService.Limits.maxPendingOutboundPackets)
    }

    /// Opens the next airtime window and returns the packets the radio sent in
    /// it, in order.
    func packetsSentInNextWindow() throws -> [BitchatPacket] {
        #expect(backend.sentChunks.count == framesAlreadySent)
        clock.now += 61
        bridge.drainOutboundQueue()

        var reassembler = LoRaReassemblyBuffer()
        var packets: [BitchatPacket] = []
        for bytes in backend.sentChunks.dropFirst(framesAlreadySent) {
            let chunk = try #require(LoRaChunkFrame.decode(bytes))
            if let raw = reassembler.insert(chunk, now: clock.now) {
                packets.append(try #require(BitchatPacket.from(raw)))
            }
        }
        return packets
    }
}

// MARK: - Packets

private func makePacket(
    _ type: MessageType,
    payload: Data,
    sender: UInt8 = 1,
    timestamp: UInt64
) -> BitchatPacket {
    BitchatPacket(
        type: type.rawValue,
        senderID: Data(repeating: sender, count: 8),
        recipientID: nil,
        timestamp: timestamp,
        payload: payload,
        signature: nil,
        ttl: 5
    )
}

private func makePublicChat() -> BitchatPacket {
    makePacket(.message, payload: Data("public chat".utf8), timestamp: startOfTestMs + 100)
}

private func makeCourierMail() throws -> BitchatPacket {
    let envelope = CourierEnvelope(
        recipientTag: Data(repeating: 0xAB, count: CourierEnvelope.tagLength),
        expiry: startOfTestMs + 3_600_000,
        ciphertext: Data(repeating: 0x42, count: 64)
    )
    return makePacket(.courierEnvelope, payload: try #require(envelope.encode()), timestamp: startOfTestMs + 101)
}

private func packetIDs(_ packets: [BitchatPacket]) -> [UInt32] {
    packets.map { LoRaFrameCodec.stablePacketID(for: $0) }
}

/// A well-formed group envelope for a group this device does not hold. The
/// mesh relays it on framing alone; nobody here can open it.
private func unreadableGroupPayload(_ seed: UInt8) throws -> Data {
    try GroupMessageEnvelope(
        groupID: Data(repeating: 0xEE, count: BitchatGroup.groupIDLength),
        epoch: 1,
        nonce: Data(repeating: seed, count: 12),
        ciphertext: Data(repeating: seed, count: 40)
    ).encode()
}

// MARK: - Group authentication

/// Stands in for the group store: authenticates exactly the payloads a test
/// registers, each as the message it names.
@MainActor
private final class ScriptedGroupAuthenticator {
    private var messages: [Data: LoRaAuthenticatedGroupMessage] = [:]

    init(attachedTo bridge: LoRaBridgeService) {
        bridge.authenticateGroupMessage = { [self] payload in messages[payload] }
    }

    /// Returns a payload that authenticates as message `name`, signed by the
    /// roster member with sender ID `author` at `signedAtMs`.
    func payload(named name: String, author: UInt8, signedAtMs: UInt64) -> Data {
        let payload = Data("sealed:\(name)".utf8)
        messages[payload] = LoRaAuthenticatedGroupMessage(
            messageIdentity: Data(name.utf8),
            authorID: Data(repeating: author, count: 8),
            signedAtMs: signedAtMs
        )
        return payload
    }
}

private struct CrewIdentity {
    let fingerprint: String
    /// The mesh sender ID is the first eight bytes of the Noise fingerprint.
    let senderID: Data
    private let signingKey = Curve25519.Signing.PrivateKey()

    init(seed: UInt8) {
        fingerprint = Data(repeating: seed, count: 32).hexEncodedString()
        senderID = Data(repeating: seed, count: 8)
    }

    var member: GroupMember {
        GroupMember(
            fingerprint: fingerprint,
            signingKey: signingKey.publicKey.rawRepresentation,
            nickname: "crew-\(fingerprint.prefix(2))"
        )
    }

    func sign(_ data: Data) -> Data? {
        try? signingKey.signature(for: data)
    }
}

/// A group this device holds: owner and crewmate on the roster, key in the
/// store. The stranger is on no roster.
@MainActor
private struct HeldCrew {
    let owner = CrewIdentity(seed: 0xA1)
    let crewmate = CrewIdentity(seed: 0xB2)
    let stranger = CrewIdentity(seed: 0xC3)
    let groupID = Data(repeating: 0x6A, count: BitchatGroup.groupIDLength)
    let epoch: UInt32 = 3
    let key = Data(repeating: 0x4B, count: BitchatGroup.keyLength)
    let store: GroupStore

    init() throws {
        let suite = "chat.bitchat.lora-priority.groups.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        store = GroupStore(keychain: MockKeychain(), persistsToDisk: false, defaults: defaults)
        let group = BitchatGroup(
            groupID: groupID,
            name: "crew",
            epoch: epoch,
            members: [owner.member, crewmate.member],
            creatorFingerprint: owner.fingerprint
        )
        try #require(store.upsert(group, key: key))
    }

    func seal(
        from sender: CrewIdentity,
        signedAtMs: UInt64,
        groupID: Data? = nil,
        epoch: UInt32? = nil,
        key: Data? = nil
    ) throws -> Data {
        try GroupCrypto.sealMessage(
            content: "SOS",
            messageID: UUID().uuidString,
            senderNickname: sender.member.nickname,
            senderSigningKey: sender.member.signingKey,
            timestampMs: signedAtMs,
            groupID: groupID ?? self.groupID,
            epoch: epoch ?? self.epoch,
            key: key ?? self.key,
            sign: sender.sign
        )
    }

    func authenticate(_ payload: Data, blocked: Set<String> = []) -> LoRaAuthenticatedGroupMessage? {
        LoRaAuthenticatedGroupMessage.authenticate(
            payload,
            groupStore: store,
            isBlocked: { blocked.contains($0) }
        )
    }
}

// MARK: - Tests

@Suite("LoRa bridge airtime priority for group packets")
@MainActor
struct LoRaBridgeGroupPriorityTests {
    @Test func packetThatOnlyClaimsTheGroupTypeWaitsBehindPublicChatQueuedBeforeIt() throws {
        let queued = QueuedBridge()
        let chat = makePublicChat()
        let claimed = makePacket(.groupMessage, payload: try unreadableGroupPayload(1), sender: 2, timestamp: startOfTestMs + 102)
        #expect(queued.offer(chat))
        #expect(queued.offer(claimed))

        let sent = try queued.packetsSentInNextWindow()
        #expect(sent.map(\.payload) == [chat.payload, claimed.payload])
    }

    @Test func floodOfPacketsThatOnlyClaimTheGroupTypeLeavesQueuedCourierMailInPlace() throws {
        let queued = QueuedBridge()
        let mail = try makeCourierMail()
        #expect(queued.offer(mail))
        try queued.floodWithClaimedGroupPackets()

        let sent = try queued.packetsSentInNextWindow()
        #expect(sent.first?.type == MessageType.courierEnvelope.rawValue)
    }

    @Test func authenticatedGroupMessageIsSentFirstAndOutlastsAFloodOfClaimedGroupPackets() throws {
        let queued = QueuedBridge()
        let authenticator = ScriptedGroupAuthenticator(attachedTo: queued.bridge)
        let mail = try makeCourierMail()
        let sos = makePacket(
            .groupMessage,
            payload: authenticator.payload(named: "sos", author: 2, signedAtMs: startOfTestMs + 102),
            sender: 2,
            timestamp: startOfTestMs + 102
        )
        #expect(queued.offer(makePublicChat()))
        #expect(queued.offer(mail))
        #expect(queued.offer(sos))
        try queued.floodWithClaimedGroupPackets()

        let sent = try queued.packetsSentInNextWindow()
        #expect(sent.first?.payload == sos.payload)
        #expect(sent.dropFirst().first?.type == MessageType.courierEnvelope.rawValue)
    }

    /// The outer header of a group packet is unsigned. Whoever heard a sealed
    /// message can send it again as a new packet.
    @Test func sealedMessageSentAgainUnderNewTimestampsEarnsPriorityOnce() throws {
        let queued = QueuedBridge()
        let authenticator = ScriptedGroupAuthenticator(attachedTo: queued.bridge)
        let sealedSOS = authenticator.payload(named: "sos", author: 2, signedAtMs: startOfTestMs + 100)
        let first = makePacket(.groupMessage, payload: sealedSOS, sender: 2, timestamp: startOfTestMs + 100)
        let mail = try makeCourierMail()
        #expect(queued.offer(first))
        #expect(queued.offer(mail))

        for index in 0..<(2 * LoRaBridgeService.Limits.maxPendingOutboundPackets) {
            queued.offer(makePacket(
                .groupMessage,
                payload: sealedSOS,
                sender: 2,
                timestamp: startOfTestMs + 200 + UInt64(index)
            ))
        }

        let checkIn = makePacket(
            .groupMessage,
            payload: authenticator.payload(named: "check-in", author: 3, signedAtMs: startOfTestMs + 300),
            sender: 3,
            timestamp: startOfTestMs + 300
        )
        #expect(queued.offer(checkIn))

        let sent = try queued.packetsSentInNextWindow()
        try #require(sent.count == LoRaRegionPreset.longFast.maxFramesPerMinute)
        #expect(packetIDs(Array(sent.prefix(2))) == packetIDs([first, checkIn]))
        #expect(sent[2].type == MessageType.courierEnvelope.rawValue)
        #expect(sent.dropFirst(3).allSatisfy { $0.payload == sealedSOS && $0.timestamp != first.timestamp })
    }

    /// Only the author's device broadcasts a group message. A copy under
    /// another sender ID, or dated before the message was signed, was wrapped
    /// by someone else, and its header can make receivers drop it.
    @Test func copyWrappedBySomeoneElseDoesNotUseUpTheMessagePriority() throws {
        let queued = QueuedBridge()
        let authenticator = ScriptedGroupAuthenticator(attachedTo: queued.bridge)
        let signedAtMs = startOfTestMs + 110
        let sealedSOS = authenticator.payload(named: "sos", author: 2, signedAtMs: signedAtMs)

        let chat = makePublicChat()
        let underAnotherSender = makePacket(.groupMessage, payload: sealedSOS, sender: 9, timestamp: signedAtMs)
        let datedBeforeTheMessage = makePacket(
            .groupMessage,
            payload: sealedSOS,
            sender: 2,
            timestamp: signedAtMs - TransportConfig.bleMaxTimestampSkewMs - 1
        )
        let fromAuthor = makePacket(.groupMessage, payload: sealedSOS, sender: 2, timestamp: signedAtMs + 1)
        for packet in [chat, underAnotherSender, datedBeforeTheMessage, fromAuthor] {
            #expect(queued.offer(packet))
        }

        let sent = try queued.packetsSentInNextWindow()
        #expect(packetIDs(sent) == packetIDs([fromAuthor, chat, underAnotherSender, datedBeforeTheMessage]))
    }

    @Test func groupMessageSignedTooLongAgoOrTooFarAheadEarnsNoPriority() throws {
        let queued = QueuedBridge()
        let authenticator = ScriptedGroupAuthenticator(attachedTo: queued.bridge)
        let window = LoRaGroupPriorityLedger.maxMessageAgeMs
        let skew = TransportConfig.bleMaxTimestampSkewMs

        let chat = makePublicChat()
        let old = makePacket(
            .groupMessage,
            payload: authenticator.payload(named: "old", author: 2, signedAtMs: startOfTestMs - window - 1),
            sender: 2,
            timestamp: startOfTestMs + 102
        )
        // One minute past the allowed clock skew, whatever the queue clock reads.
        let ahead = makePacket(
            .groupMessage,
            payload: authenticator.payload(named: "ahead", author: 3, signedAtMs: startOfTestMs + skew + 60_000),
            sender: 3,
            timestamp: startOfTestMs + skew + 60_000
        )
        let recent = makePacket(
            .groupMessage,
            payload: authenticator.payload(named: "recent", author: 4, signedAtMs: startOfTestMs - window + 60_000),
            sender: 4,
            timestamp: startOfTestMs + 104
        )
        for packet in [chat, old, ahead, recent] {
            #expect(queued.offer(packet))
        }

        let sent = try queued.packetsSentInNextWindow()
        #expect(sent.map(\.payload) == [recent, chat, old, ahead].map(\.payload))
    }

    @Test func recordThatOverflowsNeverLetsADroppedMessageEarnPriorityAgain() {
        var ledger = LoRaGroupPriorityLedger()
        let nowMs = startOfTestMs
        func message(_ index: Int) -> LoRaAuthenticatedGroupMessage {
            LoRaAuthenticatedGroupMessage(
                messageIdentity: Data("message-\(index)".utf8),
                authorID: Data(repeating: 2, count: 8),
                signedAtMs: nowMs - 600_000 + UInt64(index)
            )
        }
        func earnsPriority(_ message: LoRaAuthenticatedGroupMessage) -> Bool {
            ledger.grantsPriority(to: message, nowMs: nowMs)
        }

        // One more than the record holds: the message signed first is dropped.
        for index in 0...LoRaGroupPriorityLedger.maxTrackedMessages {
            #expect(earnsPriority(message(index)))
        }

        #expect(!earnsPriority(message(0)))
        #expect(!earnsPriority(message(1)))
        // Unknown to the record, but signed no later than the dropped one:
        // it cannot be told from a repeat.
        let unseenButOlder = LoRaAuthenticatedGroupMessage(
            messageIdentity: Data("never seen".utf8),
            authorID: Data(repeating: 2, count: 8),
            signedAtMs: message(0).signedAtMs
        )
        #expect(!earnsPriority(unseenButOlder))
        #expect(earnsPriority(message(10_000)))

        ledger.reset()
        #expect(earnsPriority(message(0)))
    }

    @Test func onlyAMessageSealedForAHeldGroupAndSignedByAnUnblockedRosterMemberAuthenticates() throws {
        let crew = try HeldCrew()
        let signedAtMs = startOfTestMs + 5

        let fromCrewmate = try crew.seal(from: crew.crewmate, signedAtMs: signedAtMs)
        let authenticated = try #require(crew.authenticate(fromCrewmate))
        #expect(authenticated.signedAtMs == signedAtMs)
        #expect(authenticated.authorID == crew.crewmate.senderID)
        // The device's own messages are sealed and signed the same way.
        let fromOwner = try crew.seal(from: crew.owner, signedAtMs: signedAtMs)
        #expect(crew.authenticate(fromOwner) != nil)

        // Knows the group ID from the air, but not the key.
        let wrongKey = Data(repeating: 0x00, count: BitchatGroup.keyLength)
        let withoutTheKey = try crew.seal(from: crew.crewmate, signedAtMs: signedAtMs, key: wrongKey)
        #expect(crew.authenticate(withoutTheKey) == nil)
        // Holds the key, but is not on the roster.
        let fromStranger = try crew.seal(from: crew.stranger, signedAtMs: signedAtMs)
        #expect(crew.authenticate(fromStranger) == nil)
        #expect(crew.authenticate(fromCrewmate, blocked: [crew.crewmate.fingerprint]) == nil)
        let earlierEpoch = try crew.seal(from: crew.crewmate, signedAtMs: signedAtMs, epoch: crew.epoch - 1)
        #expect(crew.authenticate(earlierEpoch) == nil)
        let otherGroupID = Data(repeating: 0x11, count: BitchatGroup.groupIDLength)
        let forAnotherGroup = try crew.seal(from: crew.crewmate, signedAtMs: signedAtMs, groupID: otherGroupID)
        #expect(crew.authenticate(forAnotherGroup) == nil)
        let unreadable = try unreadableGroupPayload(1)
        #expect(crew.authenticate(unreadable) == nil)
        #expect(crew.authenticate(Data("not an envelope".utf8)) == nil)

        // Bytes outside the seal do not make it another message.
        let withExtraField = fromCrewmate + Data([0x7F, 0x00, 0x01, 0xFF])
        #expect(crew.authenticate(withExtraField) == authenticated)
        let secondMessage = try crew.seal(from: crew.crewmate, signedAtMs: signedAtMs)
        #expect(crew.authenticate(secondMessage) != authenticated)
    }

    @Test func crewmateSOSSealedForAHeldGroupIsSentBeforePublicChatQueuedAheadOfIt() throws {
        let queued = QueuedBridge()
        let crew = try HeldCrew()
        queued.bridge.authenticateGroupMessage = { payload in crew.authenticate(payload) }

        let chat = makePublicChat()
        let fromStranger = makePacket(
            .groupMessage,
            payload: try crew.seal(from: crew.stranger, signedAtMs: startOfTestMs + 101),
            sender: 0xC3,
            timestamp: startOfTestMs + 101
        )
        let sos = makePacket(
            .groupMessage,
            payload: try crew.seal(from: crew.crewmate, signedAtMs: startOfTestMs + 102),
            sender: 0xB2,
            timestamp: startOfTestMs + 102
        )
        for packet in [chat, fromStranger, sos] {
            #expect(queued.offer(packet))
        }

        let sent = try queued.packetsSentInNextWindow()
        #expect(sent.map(\.payload) == [sos, chat, fromStranger].map(\.payload))
    }
}
