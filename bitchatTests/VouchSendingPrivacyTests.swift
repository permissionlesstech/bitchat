//
// VouchSendingPrivacyTests.swift
// bitchatTests
//
// A vouch tells one verified contact which other contacts this device
// verified. These tests drive a real `ChatViewModel` over a mock transport
// and assert what reaches the wire: nothing in Stealth Mode, nothing while
// the user has vouching turned off, nothing to or about a blocked contact,
// and nothing to or about a contact whose verification was removed. The last
// tests use real mesh services, where a vouch can wait for a handshake, for a
// link, or in a link that is busy. The exchange policy itself is covered
// against a mock context in `ChatVouchCoordinatorContextTests`.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
@preconcurrency import CoreBluetooth
import CryptoKit
import Foundation
import Testing

@testable import bitchat

@Suite("Vouches follow Stealth Mode, the vouching setting, blocks and removed verification")
@MainActor
struct VouchSendingPrivacyTests {
    private struct Contact {
        let peerID: PeerID
        let fingerprint: String
        let noiseKey: Data
        let signingKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation

        init(_ byte: UInt8) {
            let hex = String(format: "%02x", byte)
            fingerprint = String(repeating: hex, count: 32)
            peerID = PeerID(str: String(repeating: hex, count: 8))
            noiseKey = Data(repeating: byte, count: 32)
        }
    }

    @MainActor
    private struct Device {
        let viewModel: ChatViewModel
        let transport: MockTransport
        let identityManager: SecureIdentityStateManager
        let defaults: UserDefaults

        /// Makes `contact` a verified contact whose signing key is known, as
        /// its announce followed by a QR scan does.
        func verify(_ contact: Contact) {
            transport.peerFingerprints[contact.peerID] = contact.fingerprint
            identityManager.upsertCryptographicIdentity(
                fingerprint: contact.fingerprint,
                noisePublicKey: contact.noiseKey,
                signingPublicKey: contact.signingKey,
                claimedNickname: nil
            )
            viewModel.verifyFingerprint(for: contact.peerID)
        }

        /// The two triggers that fire while a contact is in range: its Noise
        /// session coming up, and its announce arriving.
        func meet(_ contact: Contact) {
            viewModel.vouchCoordinator.peerAuthenticated(contact.peerID, fingerprint: contact.fingerprint)
            viewModel.vouchCoordinator.peersUpdated([contact.peerID])
        }

        func setMode(_ mode: PrivacyMode) {
            PrivacyModeSettings.setMode(mode, in: defaults, notificationCenter: NotificationCenter())
        }

        /// The fingerprints named in everything sent to `contact` so far.
        func fingerprintsVouched(to contact: Contact) -> [String] {
            transport.sentVouchAttestations
                .filter { $0.1 == contact.peerID }
                .flatMap { VouchAttestation.decodeList(from: $0.0) }
                .map(\.voucheeFingerprintHex)
        }
    }

    private let alice = Contact(0xa1)
    private let bob = Contact(0xb2)
    private let carol = Contact(0xc3)

    private func withDevice(_ body: @MainActor (Device) throws -> Void) throws {
        let suiteName = "VouchSendingPrivacyTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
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
            panicMediaWipe: {}
        )
        try body(Device(
            viewModel: viewModel,
            transport: transport,
            identityManager: identityManager,
            defaults: defaults
        ))
    }

    // MARK: - What is sent

    @Test("A verified contact in range is told who else was verified, once")
    func everydayModeVouchesForOtherVerifiedContacts() throws {
        try withDevice { device in
            device.verify(alice)
            device.verify(bob)

            device.meet(alice)

            #expect(device.fingerprintsVouched(to: alice) == [bob.fingerprint])
            #expect(device.transport.sentVouchAttestations.count == 1)
        }
    }

    // MARK: - Stealth Mode

    @Test("Stealth Mode sends no vouch, and leaving it sends the one that was held back")
    func stealthModeSendsNoVouch() throws {
        try withDevice { device in
            device.verify(alice)
            device.verify(bob)
            device.setMode(.stealth)

            device.meet(alice)

            #expect(device.transport.sentVouchAttestations.isEmpty)
            // A batch that was never sent does not use up the daily limit.
            #expect(device.identityManager.lastVouchBatchSent(to: alice.fingerprint) == nil)

            device.setMode(.everyday)
            device.meet(alice)

            #expect(device.fingerprintsVouched(to: alice) == [bob.fingerprint])
        }
    }

    // MARK: - The setting

    @Test("With vouching turned off nothing is sent, and turning it on sends what was held back")
    func vouchingTurnedOffSendsNoVouch() throws {
        try withDevice { device in
            device.verify(alice)
            device.verify(bob)
            VouchSettings.setEnabled(false, in: device.defaults)

            device.meet(alice)

            #expect(device.transport.sentVouchAttestations.isEmpty)
            #expect(device.identityManager.lastVouchBatchSent(to: alice.fingerprint) == nil)

            VouchSettings.setEnabled(true, in: device.defaults)
            device.meet(alice)

            #expect(device.fingerprintsVouched(to: alice) == [bob.fingerprint])
        }
    }

    @Test("Vouching is on until the user turns it off, and Stealth Mode overrides the choice without changing it")
    func settingIsOnByDefaultAndOffInStealthMode() throws {
        let suiteName = "VouchSendingPrivacyTests.setting.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let center = NotificationCenter()

        #expect(VouchSettings.storedEnabled(in: defaults))
        #expect(VouchSettings.isEnabled(in: defaults))

        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: center)
        #expect(!VouchSettings.isEnabled(in: defaults))
        #expect(VouchSettings.storedEnabled(in: defaults))

        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: center)
        #expect(VouchSettings.isEnabled(in: defaults))

        VouchSettings.setEnabled(false, in: defaults)
        #expect(!VouchSettings.storedEnabled(in: defaults))
        #expect(!VouchSettings.isEnabled(in: defaults))
    }

    @Test("A panic wipe keeps vouching off, and returns a stored on to the default")
    func panicWipeKeepsVouchingOff() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            for storedChoice in [false, true] {
                let suiteName = "VouchSendingPrivacyTests.panic.\(UUID().uuidString)"
                let defaults = try #require(UserDefaults(suiteName: suiteName))
                defaults.removePersistentDomain(forName: suiteName)
                defer { defaults.removePersistentDomain(forName: suiteName) }
                VouchSettings.setEnabled(storedChoice, in: defaults)

                let keychain = MockKeychain()
                let viewModel = ChatViewModel(
                    keychain: keychain,
                    idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                    identityManager: MockIdentityManager(keychain),
                    transport: MockTransport(),
                    locationManager: LocationChannelManager(storage: defaults),
                    userDefaults: defaults,
                    panicMediaWipe: {}
                )
                viewModel.panicClearAllData()

                if storedChoice {
                    #expect(defaults.object(forKey: VouchSettings.enabledKey) == nil)
                } else {
                    #expect(!VouchSettings.storedEnabled(in: defaults))
                }
            }
        }
    }

    // MARK: - Blocked contacts

    @Test("A blocked contact receives no vouch until it is unblocked")
    func blockedRecipientReceivesNoVouch() throws {
        try withDevice { device in
            device.verify(alice)
            device.verify(bob)
            device.identityManager.setBlocked(alice.fingerprint, isBlocked: true)

            device.meet(alice)

            #expect(device.transport.sentVouchAttestations.isEmpty)
            #expect(device.identityManager.lastVouchBatchSent(to: alice.fingerprint) == nil)

            device.identityManager.setBlocked(alice.fingerprint, isBlocked: false)
            device.meet(alice)

            #expect(device.fingerprintsVouched(to: alice) == [bob.fingerprint])
        }
    }

    @Test("A blocked contact is not vouched for")
    func blockedContactIsNotVouchedFor() throws {
        try withDevice { device in
            device.verify(alice)
            device.verify(bob)
            device.verify(carol)
            device.identityManager.setBlocked(bob.fingerprint, isBlocked: true)

            device.meet(alice)

            #expect(device.fingerprintsVouched(to: alice) == [carol.fingerprint])
        }
    }

    @Test("Nothing is sent when the only other verified contact is blocked")
    func onlyBlockedContactsLeaveNothingToSend() throws {
        try withDevice { device in
            device.verify(alice)
            device.verify(bob)
            device.identityManager.setBlocked(bob.fingerprint, isBlocked: true)

            device.meet(alice)

            #expect(device.transport.sentVouchAttestations.isEmpty)
            #expect(device.identityManager.lastVouchBatchSent(to: alice.fingerprint) == nil)
        }
    }

    // MARK: - Removed verification

    @Test("A contact whose verification was removed receives no vouch")
    func unverifiedRecipientReceivesNoVouch() throws {
        try withDevice { device in
            device.verify(alice)
            device.verify(bob)
            device.viewModel.unverifyFingerprint(for: alice.peerID)

            device.meet(alice)

            #expect(device.transport.sentVouchAttestations.isEmpty)
        }
    }

    @Test("A contact whose verification was removed is not vouched for")
    func unverifiedContactIsNotVouchedFor() throws {
        try withDevice { device in
            device.verify(alice)
            device.verify(bob)
            device.verify(carol)
            device.viewModel.unverifyFingerprint(for: bob.peerID)

            device.meet(alice)

            #expect(device.fingerprintsVouched(to: alice) == [carol.fingerprint])
        }
    }

    // MARK: - Waiting in the mesh service

    enum ChangeWhileWaiting: CaseIterable {
        case nothing
        case vouchingTurnedOff
        case stealthModeEntered
        case recipientBlocked
        case recipientUnverified
        case listedContactBlocked
        case listedContactUnverified
    }

    private final class OutboundPackets: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [BitchatPacket] = []

        func append(_ packet: BitchatPacket) {
            lock.withLock { storage.append(packet) }
        }

        var encrypted: [BitchatPacket] {
            lock.withLock { storage.filter { $0.type == MessageType.noiseEncrypted.rawValue } }
        }

        var fragments: [BitchatPacket] {
            lock.withLock { storage.filter { $0.type == MessageType.fragment.rawValue } }
        }
    }

    /// The two places where bytes wait when a link has them and Bluetooth is
    /// not ready to take them.
    enum BusyLink: CaseIterable {
        /// This device connected to the contact, and writes to it.
        case writesToAPeripheral
        /// The contact connected to this device, and is notified.
        case notificationsToACentral
    }

    /// Two mesh services without a radio. The sender verified the recipient
    /// and Carol, and holds a signed list that names Carol.
    @MainActor
    private struct MeshPair {
        let sender: BLEService
        let recipient: BLEService
        let identityManager: SecureIdentityStateManager
        let recipientFingerprint: String
        let listedFingerprint: String
        let list: Data
        /// Every packet the sender gave to its links, in order.
        let packets = OutboundPackets()

        func sendVouch() async {
            sender.sendVouchAttestations(list, to: recipient.myPeerID)
            await sender._test_drainAllPipelines()
        }

        func completeHandshake() throws {
            let first = try sender._test_noiseInitiateHandshake(with: recipient.myPeerID)
            let second = try #require(try recipient._test_noiseProcessHandshakeMessage(from: sender.myPeerID, message: first))
            let third = try #require(try sender._test_noiseProcessHandshakeMessage(from: recipient.myPeerID, message: second))
            _ = try recipient._test_noiseProcessHandshakeMessage(from: sender.myPeerID, message: third)
        }

        func make(_ change: ChangeWhileWaiting) {
            switch change {
            case .nothing:
                break
            case .vouchingTurnedOff:
                VouchSettings.setEnabled(false)
            case .stealthModeEntered:
                TestEnvironment.appUserDefaults.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
            case .recipientBlocked:
                identityManager.setBlocked(recipientFingerprint, isBlocked: true)
            case .recipientUnverified:
                identityManager.setVerified(fingerprint: recipientFingerprint, verified: false)
            case .listedContactBlocked:
                identityManager.setBlocked(listedFingerprint, isBlocked: true)
            case .listedContactUnverified:
                identityManager.setVerified(fingerprint: listedFingerprint, verified: false)
            }
        }

        /// What the mesh service does when a link to a peer becomes usable.
        func linkAppears() async {
            sender.engine.linkLayerDidBecomeReadyForPostSubscribeAnnounce(sendAnnounce: false, afterDelay: nil)
            await sender._test_drainAllPipelines()
        }

        /// The first byte of each payload in `packets`, as the recipient
        /// decrypts it. The recipient refuses a packet it has already
        /// decrypted, so a test reads each packet once.
        func payloadTypes(of packets: [BitchatPacket]) throws -> [UInt8?] {
            try packets.map { try recipient.engine.noiseService.decrypt($0.payload, from: sender.myPeerID).first }
        }

        /// The packets given to the links so far that carry a vouch.
        func vouchPackets() throws -> [BitchatPacket] {
            let encrypted = packets.encrypted
            return try zip(encrypted, payloadTypes(of: encrypted))
                .filter { $0.1 == NoisePayloadType.vouch.rawValue }
                .map(\.0)
        }

        /// Takes the vouch that waits for a link out of the mesh service,
        /// with the fingerprints the service keeps beside it.
        func takeWaitingVouch() throws -> (packet: BitchatPacket, fingerprints: [String]) {
            let waiting = sender.onEngine {
                sender.engine.pendingDirectedRelays
                    .drainUnexpired(now: Date(), window: TransportConfig.bleDirectedSpoolWindowSeconds)
            }
            let vouch = try #require(waiting.first { $0.vouchFingerprints != nil })
            return (vouch.packet, try #require(vouch.vouchFingerprints))
        }

        /// The fragments the mesh service makes of `packet` for a link that
        /// takes less than the packet in one write.
        func fragments(of packet: BitchatPacket) throws -> [BitchatPacket] {
            try #require(BLEOutboundFragmentPlanner.makePlan(
                packet: packet,
                pad: BLEOutboundPacketPolicy.padsBLEFrame(for: packet.type),
                maxChunk: MeshPair.smallLinkChunk,
                directedPeer: recipient.myPeerID,
                defaultChunkSize: MeshPair.smallLinkChunk,
                bleMaxMTU: 512
            )).fragmentPackets
        }

        /// The smallest chunk the mesh service cuts a packet into.
        static let smallLinkChunk = 64
        static let peripheralID = "busy-peripheral"

        /// Gives the bytes of each packet to a link that Bluetooth does not
        /// take them from yet, with the condition the mesh service gives the
        /// link layer for a packet that carries these fingerprints. Returns
        /// the bytes.
        ///
        /// A write to a peripheral needs a CoreBluetooth peripheral, which a
        /// test cannot make, so those bytes go into the link layer's buffer
        /// directly. A notification goes through the link layer: without
        /// Bluetooth it never finds the link ready.
        func giveToABusyLink(
            _ packets: [BitchatPacket],
            naming fingerprints: [String],
            _ link: BusyLink
        ) throws -> [Data] {
            let linkLayer = sender.linkLayer
            return try packets.map { packet -> Data in
                let bytes = try #require(
                    packet.toBinaryData(padding: BLEOutboundPacketPolicy.padsBLEFrame(for: packet.type))
                )
                let condition = sender.engine.vouchCondition(naming: fingerprints, in: packet)
                switch link {
                case .writesToAPeripheral:
                    sender.bleQueue.sync {
                        _ = linkLayer.pendingPeripheralWrites.enqueue(
                            data: bytes,
                            for: MeshPair.peripheralID,
                            priority: BLEOutboundPacketPolicy.priority(for: packet, data: bytes),
                            capBytes: TransportConfig.blePendingWriteBufferCapBytes,
                            onlyIf: condition
                        )
                    }
                case .notificationsToACentral:
                    linkLayer.apply(notification(of: bytes, onlyIf: condition))
                    settleBluetoothQueue()
                }
                return bytes
            }
        }

        func notification(of bytes: Data, onlyIf condition: BLEOutboundCondition?) -> BLELinkEffect {
            .notifyCentrals(
                data: bytes,
                centrals: [],
                characteristic: CBMutableCharacteristic(
                    type: BLEService.characteristicUUID,
                    properties: BLELinkLayer.peripheralCharacteristicProperties,
                    value: nil,
                    permissions: BLELinkLayer.peripheralCharacteristicPermissions
                ),
                context: "encrypted",
                onlyIf: condition
            )
        }

        /// Returns when the link layer has done what a notification asked
        /// for: one turn of its queue tries Bluetooth, and a second turn
        /// keeps the bytes that Bluetooth did not take.
        func settleBluetoothQueue() {
            sender.bleQueue.sync {}
            sender.bleQueue.sync {}
        }

        /// The bytes Bluetooth gets when the link becomes ready for up to
        /// `limit` more. The link layer drains the same buffer with the same
        /// call when CoreBluetooth reports that it is ready; where the link
        /// layer then calls CoreBluetooth, this records the bytes.
        func bytesBluetoothTakes(from link: BusyLink, atMost limit: Int = .max) -> [Data] {
            let linkLayer = sender.linkLayer
            return sender.bleQueue.sync { () -> [Data] in
                var taken: [Data] = []
                switch link {
                case .writesToAPeripheral:
                    linkLayer.pendingPeripheralWrites.drain(for: MeshPair.peripheralID) { write in
                        guard taken.count < limit else { return false }
                        taken.append(write.data)
                        return true
                    }
                case .notificationsToACentral:
                    linkLayer.pendingNotifications.drainPromotingOverflow(
                        capCount: TransportConfig.blePendingNotificationsCapCount
                    ) { notification in
                        guard taken.count < limit else { return false }
                        taken.append(notification.data)
                        return true
                    }
                }
                return taken
            }
        }

        func holdsNothing(_ link: BusyLink) -> Bool {
            let linkLayer = sender.linkLayer
            return sender.bleQueue.sync { () -> Bool in
                switch link {
                case .writesToAPeripheral: return linkLayer.pendingPeripheralWrites.isEmpty
                case .notificationsToACentral: return linkLayer.pendingNotifications.isEmpty
                }
            }
        }
    }

    private func makeMeshService(
        identityManager: SecureIdentityStateManager,
        clock: BLEEngineScheduling = BLEEngineDispatchScheduler()
    ) -> BLEService {
        BLEService(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: identityManager,
            initializeBluetoothManagers: false,
            engineScheduler: clock
        )
    }

    /// The mesh service reads the vouching setting and the privacy mode from
    /// the app's own defaults, so these tests run one at a time and put both
    /// back.
    private func withMeshPair(
        senderClock: BLEEngineScheduling = BLEEngineDispatchScheduler(),
        _ body: @MainActor (MeshPair) async throws -> Void
    ) async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let defaults = TestEnvironment.appUserDefaults
            let storedChoice = VouchSettings.storedEnabled()
            let storedMode = defaults.object(forKey: PrivacyModeSettings.modeKey)
            defer {
                VouchSettings.setEnabled(storedChoice)
                defaults.set(storedMode, forKey: PrivacyModeSettings.modeKey)
            }
            VouchSettings.setEnabled(true)
            defaults.set(PrivacyMode.everyday.rawValue, forKey: PrivacyModeSettings.modeKey)

            let identityManager = SecureIdentityStateManager(MockKeychain())
            let sender = makeMeshService(identityManager: identityManager, clock: senderClock)
            let recipient = makeMeshService(identityManager: SecureIdentityStateManager(MockKeychain()))
            let recipientFingerprint = recipient.noiseStaticPublicKeyData().sha256Fingerprint()
            identityManager.setVerified(fingerprint: recipientFingerprint, verified: true)
            identityManager.setVerified(fingerprint: carol.fingerprint, verified: true)
            let carolFingerprint = try #require(Data(hexString: carol.fingerprint))
            let vouch = try #require(VouchAttestation.build(
                voucheeFingerprint: carolFingerprint,
                voucheeSigningKey: carol.signingKey,
                sign: sender.noiseSignData
            ))
            let pair = MeshPair(
                sender: sender,
                recipient: recipient,
                identityManager: identityManager,
                recipientFingerprint: recipientFingerprint,
                listedFingerprint: carol.fingerprint,
                list: try #require(VouchAttestation.encodeList([vouch]))
            )
            sender._test_onOutboundPacket = { [packets = pair.packets] in packets.append($0) }

            try await body(pair)
        }
    }

    /// The coordinator checks a vouch before it gives it to the mesh service.
    /// Without a Noise session the vouch then waits there. This test makes a
    /// change in that time and reads what the recipient can decrypt.
    @Test("A vouch that waits for a handshake is checked again before it leaves", arguments: ChangeWhileWaiting.allCases)
    func waitingVouchFollowsALaterChange(_ change: ChangeWhileWaiting) async throws {
        try await withMeshPair { pair in
            await pair.sendVouch()

            pair.make(change)

            try pair.completeHandshake()
            pair.sender._test_sendPendingNoisePayloadsAfterHandshake(for: pair.recipient.myPeerID)
            // The same check applies when the session is already up.
            await pair.sendVouch()

            let received = try pair.vouchPackets()
            #expect(received.count == (change == .nothing ? 2 : 0))
        }
    }

    /// With a session but no link the mesh service encrypts the vouch and
    /// keeps the packet until a link appears. This test makes a change in
    /// that time and reads what the link is then given. A packet goes back
    /// to waiting when the link is lost before it is written, so the second
    /// argument makes the change after that has happened once.
    @Test(
        "A vouch that waits for a link is checked again before it leaves",
        arguments: ChangeWhileWaiting.allCases, [false, true]
    )
    func vouchWaitingForALinkFollowsALaterChange(_ change: ChangeWhileWaiting, afterALostLink: Bool) async throws {
        try await withMeshPair { pair in
            try pair.completeHandshake()
            await pair.sendVouch()
            let waiting = try pair.vouchPackets().map(\.payload)
            #expect(waiting.count == 1)
            if afterALostLink {
                // These services have no radio, so no link carries the packet.
                await pair.linkAppears()
            }
            let offeredBefore = pair.packets.encrypted.count

            pair.make(change)
            await pair.linkAppears()

            let offeredAgain = pair.packets.encrypted.dropFirst(offeredBefore).filter { waiting.contains($0.payload) }
            #expect(offeredAgain.count == (change == .nothing ? 1 : 0))
            // A vouch that may not leave is dropped, not kept for a later link.
            let stillHeld = pair.sender.onEngine {
                pair.sender.engine.pendingDirectedRelays
                    .drainUnexpired(now: Date(), window: TransportConfig.bleDirectedSpoolWindowSeconds)
                    .contains { waiting.contains($0.packet.payload) }
            }
            #expect(stillHeld == (change == .nothing))
        }
    }

    /// A long-range radio bridge keeps a packet in a queue of its own until
    /// it has airtime, and nothing checks the packet again there.
    @Test("A vouch is not given to the long-range radio bridge, where it would wait unchecked")
    func vouchIsNotGivenToTheRadioBridge() async throws {
        try await withMeshPair { pair in
            try pair.completeHandshake()
            let bridgedPackets = OutboundPackets()
            pair.sender.onOutboundMeshPacketForBridge = { bridgedPackets.append($0) }

            await pair.sendVouch()
            // The bridge does carry other small encrypted payloads.
            pair.sender.sendDeliveryAck(for: "message", to: pair.recipient.myPeerID)
            await pair.sender._test_drainAllPipelines()

            let bridged = try pair.payloadTypes(of: bridgedPackets.encrypted)
            #expect(bridged.contains(NoisePayloadType.delivered.rawValue))
            #expect(!bridged.contains(NoisePayloadType.vouch.rawValue))
        }
    }

    // MARK: - Waiting in a busy link

    /// With a session and a link the mesh service gives the bytes of a vouch
    /// to the link layer. When Bluetooth is not ready for them, the link
    /// layer keeps them until it is. These tests make a change in that time
    /// and read what Bluetooth is then given.
    ///
    /// No test can build a Bluetooth link, so the tests take the vouch from
    /// the mesh service where it waits for one, and give it to the link
    /// layer's own buffers as `MeshPair.giveToABusyLink` describes.
    @Test(
        "A vouch that waits in a busy link is checked again before Bluetooth gets it",
        arguments: ChangeWhileWaiting.allCases, BusyLink.allCases
    )
    func vouchInABusyLinkFollowsALaterChange(_ change: ChangeWhileWaiting, link: BusyLink) async throws {
        try await withMeshPair { pair in
            try pair.completeHandshake()
            await pair.sendVouch()
            let vouch = try pair.takeWaitingVouch()

            let bytes = try pair.giveToABusyLink([vouch.packet], naming: vouch.fingerprints, link)
            #expect(pair.bytesBluetoothTakes(from: link, atMost: 0).isEmpty)

            pair.make(change)

            #expect(pair.bytesBluetoothTakes(from: link) == (change == .nothing ? bytes : []))
            // Bytes that may not leave are dropped, not kept for later.
            #expect(pair.holdsNothing(link))
        }
    }

    /// A vouch that is larger than one write leaves as fragments. Bluetooth
    /// can take some of them and then be busy.
    @Test(
        "The rest of a fragmented vouch in a busy link does not follow the part that left",
        arguments: ChangeWhileWaiting.allCases, BusyLink.allCases
    )
    func restOfAFragmentedVouchInABusyLinkFollowsALaterChange(
        _ change: ChangeWhileWaiting,
        link: BusyLink
    ) async throws {
        try await withMeshPair { pair in
            try pair.completeHandshake()
            await pair.sendVouch()
            let vouch = try pair.takeWaitingVouch()
            let fragments = try pair.fragments(of: vouch.packet)
            #expect(fragments.count > 2)

            let bytes = try pair.giveToABusyLink(fragments, naming: vouch.fingerprints, link)
            #expect(pair.bytesBluetoothTakes(from: link, atMost: 2) == Array(bytes.prefix(2)))

            pair.make(change)

            #expect(pair.bytesBluetoothTakes(from: link) == (change == .nothing ? Array(bytes.dropFirst(2)) : []))
            #expect(pair.holdsNothing(link))
        }
    }

    /// The link layer keeps a bounded queue of notifications for a busy link,
    /// and a backlog behind the queue when it is full. Bluetooth says that it
    /// is ready again only after it has refused a notification, so a message
    /// behind a queue of vouch fragments that are all dropped has to leave in
    /// the drain that drops them.
    @Test(
        "A message behind a full queue of vouch fragments leaves when Bluetooth is next ready",
        arguments: ChangeWhileWaiting.allCases
    )
    func messageBehindAFullQueueOfVouchFragmentsLeavesInTheNextDrain(_ change: ChangeWhileWaiting) async throws {
        try await withMeshPair { pair in
            try pair.completeHandshake()
            await pair.sendVouch()
            let vouch = try pair.takeWaitingVouch()
            let fragments = try pair.fragments(of: vouch.packet)
            let queueLength = TransportConfig.blePendingNotificationsCapCount
            let filling = (0..<queueLength).map { fragments[$0 % fragments.count] }
            let link = BusyLink.notificationsToACentral

            let vouchBytes = try pair.giveToABusyLink(filling, naming: vouch.fingerprints, link)
            let message = Data("a message that is not a vouch".utf8)
            pair.sender.linkLayer.apply(pair.notification(of: message, onlyIf: nil))
            pair.settleBluetoothQueue()
            // The queue is full, so the message waits in the backlog.
            let backlogCount = pair.sender.bleQueue.sync {
                pair.sender.linkLayer.pendingNotifications.overflowCount
            }
            #expect(backlogCount == 1)

            pair.make(change)

            let taken = pair.bytesBluetoothTakes(from: link)
            #expect(taken == (change == .nothing ? vouchBytes + [message] : [message]))
            #expect(pair.holdsNothing(link))
        }
    }

    /// The link layer gives bytes to Bluetooth on a queue of its own, and
    /// Bluetooth can keep that queue busy for seconds. The mesh service has
    /// then checked the vouch, and the bytes wait for their turn.
    @Test(
        "A vouch whose turn on the Bluetooth queue comes after a change stops there",
        arguments: ChangeWhileWaiting.allCases
    )
    func vouchThatWaitsForTheBluetoothQueueFollowsALaterChange(_ change: ChangeWhileWaiting) async throws {
        try await withMeshPair { pair in
            try pair.completeHandshake()
            await pair.sendVouch()
            let vouch = try pair.takeWaitingVouch()
            let bytes = try #require(vouch.packet.toBinaryData(padding: true))
            let notification = pair.notification(
                of: bytes,
                onlyIf: pair.sender.engine.vouchCondition(naming: vouch.fingerprints, in: vouch.packet)
            )

            // The queue is busy here, so the notification waits behind this.
            pair.sender.bleQueue.sync {
                pair.sender.linkLayer.apply(notification)
                pair.make(change)
            }
            pair.settleBluetoothQueue()

            // Without Bluetooth the link layer keeps what it would have sent.
            let kept = pair.bytesBluetoothTakes(from: .notificationsToACentral)
            #expect(kept == (change == .nothing ? [bytes] : []))
        }
    }

    /// The mesh service sends the fragments of a large packet one at a time,
    /// with a pause between two. This test makes a change after the second
    /// fragment, and then gives the recipient what left.
    @Test(
        "The rest of a fragmented vouch does not leave after a change, and the recipient cannot read the part that left",
        arguments: ChangeWhileWaiting.allCases
    )
    func restOfAFragmentedVouchFollowsALaterChange(_ change: ChangeWhileWaiting) async throws {
        let clock = BLEEngineManualScheduler()
        try await withMeshPair(senderClock: clock) { pair in
            try pair.completeHandshake()
            await pair.sendVouch()
            let vouch = try pair.takeWaitingVouch()

            // What the mesh service does with a vouch that is larger than
            // the link to the recipient takes in one write.
            pair.sender.onEngine {
                _ = pair.sender.engine.sendFragmentedPacket(
                    vouch.packet,
                    pad: true,
                    maxChunk: MeshPair.smallLinkChunk,
                    directedOnlyPeer: pair.recipient.myPeerID,
                    vouchFingerprints: vouch.fingerprints
                )
            }
            // Each step of the clock lets one fragment leave.
            let pause = Double(TransportConfig.bleFragmentSpacingDirectedMs) / 1_000.0
            clock.advance(by: 0)
            clock.advance(by: pause)
            let leftBefore = pair.packets.fragments
            #expect(leftBefore.count == 2)
            let first = try #require(leftBefore.first)
            let total = try #require(BLEFragmentHeader(packet: first)).total
            #expect(total > 2)

            pair.make(change)
            for _ in 2..<total {
                clock.advance(by: pause)
            }

            let left = pair.packets.fragments
            #expect(left.count == (change == .nothing ? total : 2))

            for fragment in left {
                pair.recipient._test_handlePacket(fragment, fromPeerID: pair.sender.myPeerID)
            }
            await pair.recipient._test_drainAllPipelines()
            // The recipient decrypts a packet once and refuses it after that,
            // so a vouch that still decrypts here is one it has not read.
            let unread = (try? pair.payloadTypes(of: [vouch.packet])) == [NoisePayloadType.vouch.rawValue]
            #expect(unread == (change != .nothing))
        }
    }

    /// No test runs the lines that give a vouch to a Bluetooth link, because
    /// no test can build one. Those lines pass on the fingerprints they were
    /// given, and the condition made from them. This keeps a later line from
    /// dropping either on the way.
    @Test("The mesh service passes the mark of a vouch on to each link and each fragment")
    func meshServiceDoesNotDropTheMarkOfAVouch() throws {
        let meshFiles = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // bitchatTests
            .deletingLastPathComponent()  // repo root
            .appendingPathComponent("bitchat/Services/BLE")
        let names = try FileManager.default.contentsOfDirectory(atPath: meshFiles.path)
            .filter { $0.hasPrefix("BLEMeshEngine") && $0.hasSuffix(".swift") }
        #expect(!names.isEmpty)

        for name in names {
            let text = try String(contentsOf: meshFiles.appendingPathComponent(name), encoding: .utf8)
            for dropped in ["onlyIf: nil", "vouchFingerprints: nil"] {
                #expect(!text.contains(dropped), "\(name) gives bytes to a link with \"\(dropped)\"")
            }
        }
    }

    // MARK: - Disclosure

    /// Vouching sends something about the user's contacts to other people, so
    /// each document that lists what the app shares has to describe it.
    @Test(
        "The privacy documents describe vouching",
        arguments: ["WHITEPAPER.md", "PRIVACY_POLICY.md", "docs/privacy-assessment.md"]
    )
    func privacyDocumentDescribesVouching(_ relativePath: String) throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // bitchatTests
            .deletingLastPathComponent()  // repo root
        let text = try String(contentsOf: repoRoot.appendingPathComponent(relativePath), encoding: .utf8)

        #expect(
            text.range(of: "vouch", options: .caseInsensitive) != nil,
            "\(relativePath) does not say what a vouch tells a contact"
        )
    }
}
