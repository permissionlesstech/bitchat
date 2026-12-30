//
// PrekeyUseAndRetentionTests.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Testing
import Foundation
import BitFoundation
@testable import bitchat

/// A one-time prekey is used up only by mail the device delivers, and its
/// private key stays for as long as a sender may still seal to it.
///
/// Every sender picks a prekey from its own cached copy of a bundle and may
/// seal to that copy for seven days, so a second sender, or one who was away,
/// can seal to a prekey that someone else's mail already used. Nobody tells
/// that sender when the recipient can no longer open it.
struct PrekeyUseAndRetentionTests {

    // MARK: - Helpers

    private static let hour: TimeInterval = 60 * 60
    private static let day: TimeInterval = 24 * hour
    /// How long after a bundle's stamp a sender still seals to it.
    private static let sealingWindow = PrekeyBundleStore.Limits.maxBundleAgeForSealingSeconds
    /// How long a sealed envelope may take to arrive.
    private static let envelopeLifetime = CourierEnvelope.maxLifetimeSeconds
    private static let clockSkew = PrekeyBundleStore.Limits.maxFutureClockSkewSeconds

    private final class Clock {
        var now: Date
        init(_ now: Date) { self.now = now }
        func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    }

    private final class PacketTap: @unchecked Sendable {
        private let lock = NSLock()
        private var packets: [BitchatPacket] = []

        func record(_ packet: BitchatPacket) {
            lock.lock(); packets.append(packet); lock.unlock()
        }

        func count(ofType type: MessageType) -> Int {
            lock.lock(); defer { lock.unlock() }
            return packets.filter { $0.type == type.rawValue }.count
        }
    }

    private final class NoiseCaptureDelegate: TransportEventDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var payloads: [(peerID: PeerID, type: NoisePayloadType, payload: Data)] = []

        @MainActor
        func didReceiveTransportEvent(_ event: TransportEvent) {
            guard case let .noisePayloadReceived(peerID, type, payload, _) = event else {
                return
            }
            lock.lock(); payloads.append((peerID, type, payload)); lock.unlock()
        }

        func snapshot() -> [(peerID: PeerID, type: NoisePayloadType, payload: Data)] {
            lock.lock(); defer { lock.unlock() }
            return payloads
        }
    }

    private func makeService(keychain: MockKeychain = MockKeychain()) -> BLEService {
        let service = BLEService(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            initializeBluetoothManagers: false
        )
        service.courierStore = CourierStore(persistsToDisk: false)
        service.prekeyBundleStore = PrekeyBundleStore(persistsToDisk: false)
        return service
    }

    private func bundle(noiseKey: Data, prekeys: [PrekeyBundle.Prekey], generatedAt: UInt64) -> PrekeyBundle {
        PrekeyBundle(
            noiseStaticPublicKey: noiseKey,
            prekeys: prekeys,
            generatedAt: generatedAt,
            signature: Data(count: PrekeyBundle.signatureLength)
        )
    }

    /// An envelope for `recipientKey` that `sender` sealed to `prekey` around
    /// an arbitrary payload.
    private func envelope(
        carrying typedPayload: Data,
        from sender: NoiseEncryptionService,
        to recipientKey: Data,
        prekey: PrekeyBundle.Prekey
    ) throws -> CourierEnvelope {
        let sealed = try sender.sealPrekeyPayload(typedPayload, recipientPrekey: prekey, recipientStaticKey: recipientKey)
        let now = Date()
        return CourierEnvelope(
            recipientTag: CourierEnvelope.recipientTag(
                noiseStaticKey: recipientKey,
                epochDay: CourierEnvelope.epochDay(for: now)
            ),
            expiry: UInt64((now.timeIntervalSince1970 + Self.hour) * 1000),
            ciphertext: sealed,
            prekeyID: prekey.id
        )
    }

    /// A keychain whose prekey store published a bundle `age` ago and, a
    /// minute later, opened mail that was sealed to the bundle's first prekey.
    private func keychainWhoseFirstPrekeyWasUsed(
        ago age: TimeInterval
    ) -> (keychain: MockKeychain, offered: [PrekeyBundle.Prekey], generatedAt: UInt64) {
        let keychain = MockKeychain()
        let clock = Clock(Date().addingTimeInterval(-age))
        let store = LocalPrekeyStore(keychain: keychain, now: { clock.now })
        let (offered, generatedAt) = store.currentBundlePrekeys()
        clock.advance(60)
        #expect(store.markConsumed(offered[0].id))
        return (keychain, offered, generatedAt)
    }

    // MARK: - Only delivered mail uses a prekey up

    @Test func mailThatOpensButIsNotDeliveredLeavesThePrekeyPublished() async throws {
        let bob = makeService()
        let bobDelegate = NoiseCaptureDelegate()
        bob.eventDelegate = bobDelegate
        let bobOut = PacketTap()
        bob._test_onOutboundPacket = bobOut.record

        let bobKey = bob.noiseStaticPublicKeyData()
        let published = try #require(bob.noiseService.currentPrekeyBundle())
        #expect(published.prekeys.count == LocalPrekeyStore.Policy.batchSize)

        // A bundle is public, so anyone can seal to its prekeys. None of
        // these payloads is a message the device delivers.
        let stranger = NoiseEncryptionService(keychain: MockKeychain())
        let undelivered: [Data] = [
            Data([0xEE]) + Data("no such payload type".utf8),
            BLENoisePayloadFactory.readReceipt(originalMessageID: "not-courier-mail"),
            Data([NoisePayloadType.privateMessage.rawValue, 0x7F, 0x01])
        ]

        // Relay drop path: one envelope per payload, each to its own prekey.
        for (payload, prekey) in zip(undelivered, published.prekeys) {
            let drop = try envelope(carrying: payload, from: stranger, to: bobKey, prekey: prekey)
            // Opened and absorbed, not mistaken for someone else's mail.
            let absorbed = bob.openBridgedCourierEnvelope(drop)
            #expect(absorbed)
        }

        // Mesh path: a directed packet that reaches Bob over several hops.
        let strangerPeerID = PeerID(publicKey: stranger.getStaticPublicKeyData())
        let sentAt = UInt64(Date().timeIntervalSince1970 * 1000)
        let meshPrekeys = published.prekeys.dropFirst(undelivered.count)
        for (index, (payload, prekey)) in zip(undelivered, meshPrekeys).enumerated() {
            let sealed = try envelope(carrying: payload, from: stranger, to: bobKey, prekey: prekey)
            let packet = BitchatPacket(
                type: MessageType.courierEnvelope.rawValue,
                senderID: Data(hexString: strangerPeerID.id) ?? Data(),
                recipientID: Data(hexString: bob.myPeerID.id),
                timestamp: sentAt + UInt64(index),
                payload: try #require(sealed.encode()),
                signature: nil,
                ttl: 3
            )
            bob._test_handlePacket(packet, fromPeerID: strangerPeerID)
        }

        // A bundle broadcast would follow the open through a second queue hop.
        await bob._test_drainAllPipelines()
        await bob._test_drainAllPipelines()
        #expect(bobDelegate.snapshot().isEmpty)
        #expect(bob.courierStore.isEmpty)
        #expect(bobOut.count(ofType: .prekeyBundle) == 0)

        let afterJunk = try #require(bob.noiseService.currentPrekeyBundle())
        #expect(afterJunk.prekeys == published.prekeys)
        #expect(afterJunk.generatedAt == published.generatedAt)

        // A real message to one of the same prekeys is delivered and uses it up.
        let alice = makeService()
        #expect(alice.prekeyBundleStore.ingest(published, signingPublicKey: bob.noiseSigningPublicKeyData()))
        let mail = try #require(alice.sealBridgeCourierEnvelope(
            "still here",
            messageID: "after-junk-1",
            recipientNoiseKey: bobKey
        ))
        #expect(mail.prekeyID == published.prekeys[0].id)
        let opened = bob.openBridgedCourierEnvelope(mail)
        #expect(opened)

        let delivered = await TestHelpers.waitUntil(
            { bobDelegate.snapshot().count == 1 && bobOut.count(ofType: .prekeyBundle) == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(delivered)
        let afterMail = try #require(bob.noiseService.currentPrekeyBundle())
        #expect(!afterMail.prekeys.contains { $0.id == published.prekeys[0].id })
        #expect(afterMail.generatedAt > published.generatedAt)
    }

    // MARK: - A used prekey still opens mail from a sender who kept the old bundle

    @Test func mailSealedToAPrekeyUsedTwoDaysEarlierStillDecrypts() throws {
        let used = keychainWhoseFirstPrekeyWasUsed(ago: 50 * Self.hour)
        let bob = NoiseEncryptionService(keychain: used.keychain)
        let alice = NoiseEncryptionService(keychain: MockKeychain())
        let payload = Data("from the second sender".utf8)

        let sealed = try alice.sealPrekeyPayload(
            payload,
            recipientPrekey: used.offered[0],
            recipientStaticKey: bob.getStaticPublicKeyData()
        )
        let opened = try bob.openPrekeyPayload(sealed, prekeyID: used.offered[0].id)
        #expect(opened.payload == payload)
        #expect(opened.senderStaticKey == alice.getStaticPublicKeyData())
        // The prekey left the bundle two days ago: nothing changes for peers.
        #expect(!opened.consumedPrekey)
    }

    @Test func secondSenderWithTheSameBundleReachesTheRecipientTwoDaysLater() async throws {
        // Fifty hours ago Bob published a bundle and opened mail that another
        // sender had sealed to its first prekey.
        let used = keychainWhoseFirstPrekeyWasUsed(ago: 50 * Self.hour)
        let bob = makeService(keychain: used.keychain)
        let bobDelegate = NoiseCaptureDelegate()
        bob.eventDelegate = bobDelegate
        let bobKey = bob.noiseStaticPublicKeyData()

        // Alice cached the same bundle back then and has been out of range
        // since, so the replacement never reached her. Her copy is two days
        // old and she may seal to it for five more.
        let alice = makeService()
        let aliceCopy = bundle(noiseKey: bobKey, prekeys: used.offered, generatedAt: used.generatedAt)
        #expect(alice.prekeyBundleStore.ingest(aliceCopy, signingPublicKey: bob.noiseSigningPublicKeyData()))

        let mail = try #require(alice.sealBridgeCourierEnvelope(
            "are you safe?",
            messageID: "second-sender-1",
            recipientNoiseKey: bobKey
        ))
        // Like every sender, she takes the lowest ID that is unused in her
        // own copy: the one the other sender's mail already used.
        #expect(mail.prekeyID == used.offered[0].id)

        let opened = bob.openBridgedCourierEnvelope(mail)
        #expect(opened)
        let delivered = await TestHelpers.waitUntil(
            { bobDelegate.snapshot().count == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(delivered)
        let received = try #require(bobDelegate.snapshot().first)
        #expect(received.peerID == PeerID(hexData: alice.noiseStaticPublicKeyData()))
        #expect(PrivateMessagePacket.decode(from: received.payload)?.content == "are you safe?")
    }

    @Test func usedPrekeyOutlivesTheBundleThatOfferedItAndIsThenDeleted() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = Clock(start)
        let owner = LocalPrekeyStore(keychain: MockKeychain(), now: { clock.now })
        let noiseKey = Data(repeating: 0xA1, count: 32)

        let (offered, generatedAt) = owner.currentBundlePrekeys()
        let sender = PrekeyBundleStore(persistsToDisk: false, now: { clock.now })
        #expect(sender.ingest(bundle(noiseKey: noiseKey, prekeys: offered, generatedAt: generatedAt)))
        let usedID = offered[0].id

        // An hour later mail from someone else uses the first prekey up. It
        // makes no difference whether that mail was wanted.
        clock.advance(Self.hour)
        #expect(owner.markConsumed(usedID))

        // Just before the sender's copy turns seven days old it still hands
        // out that prekey...
        clock.now = start.addingTimeInterval(Self.sealingWindow - 60)
        #expect(sender.assignPrekey(messageID: "late", recipientNoiseKey: noiseKey)?.id == usedID)
        // ...and the envelope may take its whole lifetime to arrive. The
        // owner prunes its store on every announce in the meantime.
        clock.advance(Self.envelopeLifetime)
        owner.replenishIfNeeded()
        #expect(owner.privateKey(for: usedID) != nil)

        // After that nobody can seal to the prekey any more, and the private
        // key goes: forward secrecy for the mail sealed to it starts here.
        clock.advance(60 + Self.clockSkew + 60)
        #expect(sender.assignPrekey(messageID: "late", recipientNoiseKey: noiseKey) == nil)
        #expect(owner.privateKey(for: usedID) == nil)
        owner.replenishIfNeeded()
        #expect(owner.privateKey(for: usedID) == nil)
    }

    @Test func prekeyUsedFromAnOldBundleIsDeletedAfterTheRedeliveryGrace() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = Clock(start)
        let owner = LocalPrekeyStore(keychain: MockKeychain(), now: { clock.now })
        let (offered, _) = owner.currentBundlePrekeys()
        let usedID = offered[0].id

        // The bundle is ten days old when its first prekey is used: no sender
        // seals to a copy that old, so only redeliveries of the mail that was
        // just opened can still arrive.
        clock.advance(10 * Self.day)
        #expect(owner.markConsumed(usedID))

        clock.advance(LocalPrekeyStore.Policy.consumedGraceSeconds - 60)
        #expect(owner.privateKey(for: usedID) != nil)
        clock.advance(120)
        #expect(owner.privateKey(for: usedID) == nil)
    }

    @Test func prekeyUsedBeforeTheBundleStampWasRecordedOutlivesTheSealingWindow() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = Clock(start)
        let earlier = LocalPrekeyStore(keychain: MockKeychain(), now: { clock.now })
        let (offered, _) = earlier.currentBundlePrekeys()
        let usedID = offered[0].id
        #expect(earlier.markConsumed(usedID))

        // What an earlier build wrote: a used prekey with the time of use and
        // nothing about the bundle that offered it.
        let snapshot = try #require(earlier.exportSerialized(mintIfNeeded: false))
        let decoded = try JSONSerialization.jsonObject(with: snapshot)
        var stored = try #require(decoded as? [String: Any])
        let records = try #require(stored["records"] as? [[String: Any]])
        let knownFields: Set<String> = ["id", "privateKey", "createdAt", "consumedAt"]
        stored["records"] = records.map { $0.filter { knownFields.contains($0.key) } }
        let owner = LocalPrekeyStore(keychain: MockKeychain(), now: { clock.now })
        #expect(owner.importSerialized(try JSONSerialization.data(withJSONObject: stored)))

        // The bundle may have offered the prekey right up to that moment, so
        // a sender may seal to it for seven more days.
        clock.advance(Self.sealingWindow + Self.envelopeLifetime)
        owner.replenishIfNeeded()
        #expect(owner.privateKey(for: usedID) != nil)
        clock.advance(Self.clockSkew + 60)
        #expect(owner.privateKey(for: usedID) == nil)
    }

    // MARK: - A prekey that was never used

    @Test func rotatedOutPrekeyStillOpensMailSealedFromARecentBundle() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = Clock(start)
        let owner = LocalPrekeyStore(keychain: MockKeychain(), now: { clock.now })
        let noiseKey = Data(repeating: 0xA2, count: 32)
        let (minted, _) = owner.currentBundlePrekeys()

        // On day 26 mail uses the first prekey up. The other seven stay in
        // the bundle, which now carries a day-26 stamp.
        clock.now = start.addingTimeInterval(26 * Self.day)
        #expect(owner.markConsumed(minted[0].id))
        let (offered, generatedAt) = owner.currentBundlePrekeys()
        #expect(offered.map(\.id) == minted.dropFirst().map(\.id))
        let sender = PrekeyBundleStore(persistsToDisk: false, now: { clock.now })
        #expect(sender.ingest(bundle(noiseKey: noiseKey, prekeys: offered, generatedAt: generatedAt)))

        // Just past day 30 the unused prekeys are too old to publish and a
        // fresh batch replaces them.
        clock.now = start.addingTimeInterval(LocalPrekeyStore.Policy.unconsumedRetentionSeconds + Self.hour)
        let (replacement, replacementGeneratedAt) = owner.currentBundlePrekeys()
        #expect(Set(replacement.map(\.id)).isDisjoint(with: Set(minted.map(\.id))))
        #expect(replacementGeneratedAt > generatedAt)

        // The sender's copy is five days old on day 31, so it still seals to
        // one of the replaced prekeys.
        clock.now = start.addingTimeInterval(31 * Self.day)
        let assigned = sender.assignPrekey(messageID: "after-rotation", recipientNoiseKey: noiseKey)
        #expect(assigned?.id == offered[0].id)
        #expect(owner.privateKey(for: offered[0].id) != nil)

        // Once that copy can no longer be sealed to and its last envelope
        // has expired, the replaced private keys are deleted.
        clock.now = start.addingTimeInterval(26 * Self.day + Self.sealingWindow + Self.envelopeLifetime)
        owner.replenishIfNeeded()
        #expect(offered.allSatisfy { owner.privateKey(for: $0.id) != nil })
        clock.advance(Self.clockSkew + 60)
        owner.replenishIfNeeded()
        #expect(offered.allSatisfy { owner.privateKey(for: $0.id) == nil })
    }

    // MARK: - Every bundle the owner ever published

    @Test func noPrekeyIsDeletedWhileASenderCanStillSealToIt() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = Clock(start)
        let owner = LocalPrekeyStore(keychain: MockKeychain(), now: { clock.now })
        let noiseKey = Data(repeating: 0xA3, count: 32)

        // When mail arrives that uses a prekey up: spaced out at first, so
        // unused prekeys reach their rotation under a recent bundle stamp,
        // then a burst that forces a top-up.
        var mailDue: [TimeInterval] = [5, 12, 19, 26].map { $0 * Self.day }
            + (0..<6).map { 33 * Self.day + TimeInterval($0) * Self.hour }

        // One sender per published bundle: it caches the bundle and goes away.
        var senders: [(prekeyIDs: [UInt32], store: PrekeyBundleStore)] = []
        var lastGeneratedAt: UInt64 = 0
        // Prekey ID → latest arrival of mail that a sender may have sealed to it.
        var mayStillArrive: [UInt32: Date] = [:]
        var lostIDs: Set<UInt32> = []
        var lost: [String] = []

        for step in 0...(45 * 24) {
            clock.now = start.addingTimeInterval(TimeInterval(step) * Self.hour)

            // The owner rebuilds its bundle on every announce.
            var (prekeys, generatedAt) = owner.currentBundlePrekeys()
            if let due = mailDue.first, clock.now >= start.addingTimeInterval(due), let prekey = prekeys.first {
                mailDue.removeFirst()
                #expect(owner.markConsumed(prekey.id))
                owner.replenishIfNeeded()
                (prekeys, generatedAt) = owner.currentBundlePrekeys()
            }
            if generatedAt != lastGeneratedAt {
                lastGeneratedAt = generatedAt
                let store = PrekeyBundleStore(persistsToDisk: false, now: { clock.now })
                #expect(store.ingest(bundle(noiseKey: noiseKey, prekeys: prekeys, generatedAt: generatedAt)))
                senders.append((prekeys.map(\.id), store))
            }

            // While a sender's store still hands out a prekey from its copy,
            // any prekey in that copy may be sealed to, and the envelope then
            // has its whole lifetime to arrive.
            for sender in senders
            where sender.store.assignPrekey(messageID: "probe", recipientNoiseKey: noiseKey) != nil {
                for id in sender.prekeyIDs {
                    mayStillArrive[id] = clock.now.addingTimeInterval(Self.envelopeLifetime)
                }
            }
            for (id, arrival) in mayStillArrive.sorted(by: { $0.key < $1.key })
            where arrival >= clock.now && owner.privateKey(for: id) == nil && lostIDs.insert(id).inserted {
                lost.append("prekey \(id) on day \(step / 24), hour \(step % 24)")
            }
        }

        #expect(lost.isEmpty, "mail sealed to these prekeys could no longer be opened: \(lost)")
        #expect(mailDue.isEmpty)
        // The schedule covered used prekeys, a rotation and a top-up.
        #expect(senders.count > 10)
    }
}
