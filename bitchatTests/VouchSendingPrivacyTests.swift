//
// VouchSendingPrivacyTests.swift
// bitchatTests
//
// A vouch tells one verified contact which other contacts this device
// verified. These tests drive a real `ChatViewModel` over a mock transport
// and assert what reaches the wire: nothing in Stealth Mode, nothing while
// the user has vouching turned off, nothing to or about a blocked contact,
// and nothing to or about a contact whose verification was removed. One test
// uses real mesh services, where a vouch can wait for a handshake. The
// exchange policy itself is covered against a mock context in
// `ChatVouchCoordinatorContextTests`.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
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

    // MARK: - Waiting for a handshake

    enum ChangeWhileWaiting: CaseIterable {
        case nothing
        case vouchingTurnedOff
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
    }

    private func makeMeshService(identityManager: SecureIdentityStateManager) -> BLEService {
        BLEService(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: identityManager,
            initializeBluetoothManagers: false
        )
    }

    /// The coordinator checks a vouch before it gives it to the mesh service.
    /// Without a Noise session the vouch then waits there. This test makes a
    /// change in that time and reads what the recipient can decrypt.
    @Test("A vouch that waits for a handshake is checked again before it leaves", arguments: ChangeWhileWaiting.allCases)
    func waitingVouchFollowsALaterChange(_ change: ChangeWhileWaiting) async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let storedChoice = VouchSettings.storedEnabled()
            defer { VouchSettings.setEnabled(storedChoice) }
            VouchSettings.setEnabled(true)

            let identityManager = SecureIdentityStateManager(MockKeychain())
            let sender = makeMeshService(identityManager: identityManager)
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
            let list = try #require(VouchAttestation.encodeList([vouch]))
            let packets = OutboundPackets()
            sender._test_onOutboundPacket = { packets.append($0) }

            sender.sendVouchAttestations(list, to: recipient.myPeerID)
            await sender._test_drainAllPipelines()

            switch change {
            case .nothing:
                break
            case .vouchingTurnedOff:
                VouchSettings.setEnabled(false)
            case .recipientBlocked:
                identityManager.setBlocked(recipientFingerprint, isBlocked: true)
            case .recipientUnverified:
                identityManager.setVerified(fingerprint: recipientFingerprint, verified: false)
            case .listedContactBlocked:
                identityManager.setBlocked(carol.fingerprint, isBlocked: true)
            case .listedContactUnverified:
                identityManager.setVerified(fingerprint: carol.fingerprint, verified: false)
            }

            let first = try sender._test_noiseInitiateHandshake(with: recipient.myPeerID)
            let second = try #require(try recipient._test_noiseProcessHandshakeMessage(from: sender.myPeerID, message: first))
            let third = try #require(try sender._test_noiseProcessHandshakeMessage(from: recipient.myPeerID, message: second))
            _ = try recipient._test_noiseProcessHandshakeMessage(from: sender.myPeerID, message: third)
            sender._test_sendPendingNoisePayloadsAfterHandshake(for: recipient.myPeerID)
            // The same check applies when the session is already up.
            sender.sendVouchAttestations(list, to: recipient.myPeerID)
            await sender._test_drainAllPipelines()

            let received = try packets.encrypted
                .map { try recipient.engine.noiseService.decrypt($0.payload, from: sender.myPeerID) }
                .filter { $0.first == NoisePayloadType.vouch.rawValue }
            #expect(received.count == (change == .nothing ? 2 : 0))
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
